use std::fs::File;
use std::io::{Read, Write};
use std::path::Path;
use std::time::{SystemTime, UNIX_EPOCH};

use base64::Engine;
use base64::prelude::BASE64_STANDARD;
use flate2::Compression;
use flate2::read::DeflateDecoder;
use flate2::write::ZlibEncoder;
use plist::{Dictionary, Value};
use sha2::{Digest, Sha256};
use x509_cert::Certificate;
use x509_cert::der::Decode;
use x509_cert::der::asn1::{Ia5StringRef, PrintableStringRef, Utf8StringRef};
use zip::ZipArchive;
use zip::write::SimpleFileOptions;

use crate::models::{IpaMetadata, ProvisioningProfileInfo};

const PNG_SIG: &[u8; 8] = b"\x89PNG\r\n\x1a\n";

fn parse_mobileprovision_dict(bytes: &[u8]) -> Result<Dictionary, String> {
    let start = find_subslice(bytes, b"<?xml")
        .or_else(|| find_subslice(bytes, b"<plist"))
        .ok_or_else(|| "Không tìm thấy nội dung XML plist trong .mobileprovision".to_string())?;

    let end_rel = find_subslice(&bytes[start..], b"</plist>")
        .ok_or_else(|| "File .mobileprovision bị thiếu thẻ đóng </plist>".to_string())?;
    let end = start + end_rel + b"</plist>".len();

    plist::from_bytes(&bytes[start..end])
        .map_err(|e| format!("Lỗi phân tích .mobileprovision: {e}"))
}

/// Extracts the embedded XML plist from a CMS-signed `.mobileprovision` file.
pub fn parse_mobileprovision(bytes: &[u8]) -> Result<ProvisioningProfileInfo, String> {
    let dict = parse_mobileprovision_dict(bytes)?;

    let uuid = dict
        .get("UUID")
        .and_then(Value::as_string)
        .ok_or_else(|| "Provisioning profile thiếu UUID".to_string())?
        .to_string();

    let name = dict
        .get("Name")
        .and_then(Value::as_string)
        .unwrap_or("Provisioning Profile")
        .to_string();

    let app_id_name = dict
        .get("AppIDName")
        .and_then(Value::as_string)
        .unwrap_or("")
        .to_string();

    let team_id = dict
        .get("TeamIdentifier")
        .and_then(Value::as_array)
        .and_then(|arr| arr.first())
        .and_then(Value::as_string)
        .or_else(|| {
            dict.get("ApplicationIdentifierPrefix")
                .and_then(Value::as_array)
                .and_then(|arr| arr.first())
                .and_then(Value::as_string)
        })
        .ok_or_else(|| "Provisioning profile thiếu TeamIdentifier".to_string())?
        .to_string();

    let team_name = dict
        .get("TeamName")
        .and_then(Value::as_string)
        .unwrap_or("Personal Team")
        .to_string();

    let developer_cert_cn = extract_first_dev_cert_cn(&dict);
    let (detected_email, certificate_tag) = developer_cert_cn
        .as_deref()
        .map(parse_cert_identity_parts)
        .unwrap_or((None, None));

    let created_at_epoch = dict
        .get("CreationDate")
        .and_then(Value::as_date)
        .map(plist_date_to_epoch)
        .unwrap_or(0);

    let expires_at_epoch = dict
        .get("ExpirationDate")
        .and_then(Value::as_date)
        .map(plist_date_to_epoch)
        .ok_or_else(|| "Provisioning profile thiếu ExpirationDate".to_string())?;

    let application_identifier = dict
        .get("Entitlements")
        .and_then(Value::as_dictionary)
        .and_then(|ent| ent.get("application-identifier"))
        .and_then(Value::as_string)
        .unwrap_or("")
        .to_string();

    let prefix = format!("{team_id}.");
    let bundle_id_suffix = application_identifier
        .strip_prefix(&prefix)
        .unwrap_or(&application_identifier)
        .to_string();

    let provisioned_devices = dict
        .get("ProvisionedDevices")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(Value::as_string)
                .map(ToString::to_string)
                .collect()
        })
        .unwrap_or_default();

    let provisions_all_devices = dict
        .get("ProvisionsAllDevices")
        .and_then(Value::as_boolean)
        .unwrap_or(false);

    let developer_cert_sha256 = extract_dev_cert_sha256s(&dict);

    Ok(ProvisioningProfileInfo {
        uuid,
        name,
        team_id,
        team_name,
        app_id_name,
        application_identifier,
        bundle_id_suffix,
        developer_cert_cn,
        detected_email,
        certificate_tag,
        created_at_epoch,
        expires_at_epoch,
        provisioned_devices,
        provisions_all_devices,
        developer_cert_sha256,
    })
}

fn extract_dev_cert_sha256s(dict: &Dictionary) -> Vec<String> {
    let Some(certs) = dict.get("DeveloperCertificates").and_then(Value::as_array) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for item in certs {
        let Some(der_bytes) = item.as_data() else {
            continue;
        };
        let digest = hex::encode(Sha256::digest(der_bytes));
        if !out.contains(&digest) {
            out.push(digest);
        }
    }
    out
}

/// Extracts the `Entitlements` dictionary embedded inside a `.mobileprovision` CMS payload.
pub fn extract_mobileprovision_entitlements(bytes: &[u8]) -> Result<Dictionary, String> {
    let dict = parse_mobileprovision_dict(bytes)?;
    dict.get("Entitlements")
        .and_then(Value::as_dictionary)
        .cloned()
        .ok_or_else(|| "Provisioning profile thiếu Entitlements".to_string())
}

fn extract_first_dev_cert_cn(dict: &Dictionary) -> Option<String> {
    let certs = dict.get("DeveloperCertificates")?.as_array()?;
    for item in certs {
        let Some(der_bytes) = item.as_data() else {
            continue;
        };
        let Ok(cert) = Certificate::from_der(der_bytes) else {
            continue;
        };
        for rdn in &cert.tbs_certificate.subject.0 {
            for atv in rdn.0.iter() {
                if atv.oid.to_string() == "2.5.4.3" {
                    if let Ok(s) = Utf8StringRef::try_from(&atv.value) {
                        return Some(s.as_str().to_string());
                    }
                    if let Ok(s) = PrintableStringRef::try_from(&atv.value) {
                        return Some(s.as_str().to_string());
                    }
                    if let Ok(s) = Ia5StringRef::try_from(&atv.value) {
                        return Some(s.as_str().to_string());
                    }
                    return Some(String::from_utf8_lossy(atv.value.value()).to_string());
                }
            }
        }
    }
    None
}

pub fn parse_cert_identity_parts(cn: &str) -> (Option<String>, Option<String>) {
    let tag = cn.rfind('(').and_then(|start| {
        let rest = &cn[start + 1..];
        let end = rest.find(')')?;
        let candidate = rest[..end].trim();
        if candidate.is_empty() {
            None
        } else {
            Some(candidate.to_string())
        }
    });

    let without_prefix = cn.split(':').nth(1).unwrap_or(cn).trim();
    let without_tag = match without_prefix.rfind('(') {
        Some(idx) => without_prefix[..idx].trim(),
        None => without_prefix,
    };
    let email = if without_tag.contains('@') && !without_tag.contains(' ') {
        Some(without_tag.to_string())
    } else {
        without_prefix
            .split_whitespace()
            .find(|tok| tok.contains('@'))
            .map(ToString::to_string)
    };

    (email, tag)
}

/// Inspects an `.ipa` archive without extracting it to disk.
pub fn inspect_ipa(ipa_path: &Path) -> Result<IpaMetadata, String> {
    let file_size_bytes = std::fs::metadata(ipa_path)
        .map(|m| m.len())
        .unwrap_or(0);
    let file = File::open(ipa_path).map_err(|e| format!("Không thể mở file IPA: {e}"))?;
    let mut archive =
        ZipArchive::new(file).map_err(|e| format!("File IPA không hợp lệ (ZIP lỗi): {e}"))?;

    let mut info_plist_name: Option<String> = None;
    let mut app_dir_prefix: Option<String> = None;

    for i in 0..archive.len() {
        let entry = archive
            .by_index(i)
            .map_err(|e| format!("Lỗi đọc mục ZIP trong IPA: {e}"))?;
        let name = entry.name();
        if let Some((prefix, rest)) = split_app_bundle_entry(name) {
            if rest == "Info.plist" {
                info_plist_name = Some(name.to_string());
                app_dir_prefix = Some(prefix.to_string());
                break;
            }
        }
    }

    let info_plist_name = info_plist_name
        .ok_or_else(|| "Không tìm thấy Payload/*.app/Info.plist trong IPA".to_string())?;
    let app_dir_prefix = app_dir_prefix.unwrap_or_default();

    let info_bytes = read_zip_entry_bytes(&mut archive, &info_plist_name)?;
    let info_dict = read_app_info_dict(&info_bytes)?;

    let icon_bytes = extract_best_icon_from_zip(&mut archive, &app_dir_prefix, &info_dict);
    let icon_png_base64 = icon_bytes.map(|b| BASE64_STANDARD.encode(b));

    Ok(IpaMetadata {
        name: extract_app_name(&info_dict),
        bundle_id: extract_bundle_id(&info_dict)?,
        version: extract_version(&info_dict),
        min_os_version: info_dict
            .get("MinimumOSVersion")
            .and_then(Value::as_string)
            .map(ToString::to_string),
        icon_png_base64,
        file_size_bytes,
    })
}

/// Checks whether an `.ipa` already carries a valid `_CodeSignature` and an embedded
/// provisioning profile authorized for `device_udid` (e.g., an Xcode-built IPA).
pub fn inspect_presigned_ipa_for_device(
    ipa_path: &Path,
    device_udid: &str,
) -> Option<ProvisioningProfileInfo> {
    let file = File::open(ipa_path).ok()?;
    let mut archive = ZipArchive::new(file).ok()?;

    let mut has_code_signature = false;
    let mut profile_entry_name: Option<String> = None;

    for i in 0..archive.len() {
        let entry = archive.by_index(i).ok()?;
        let name = entry.name();
        if let Some((_, rest)) = split_app_bundle_entry(name) {
            if rest == "_CodeSignature/CodeResources" {
                has_code_signature = true;
            } else if rest == "embedded.mobileprovision" {
                profile_entry_name = Some(name.to_string());
            }
        }
        if has_code_signature && profile_entry_name.is_some() {
            break;
        }
    }

    if !has_code_signature {
        return None;
    }

    let profile_bytes = read_zip_entry_bytes(&mut archive, &profile_entry_name?).ok()?;
    let info = parse_mobileprovision(&profile_bytes).ok()?;
    let authorized_for_device = info.provisions_all_devices
        || info
            .provisioned_devices
            .iter()
            .any(|udid| udid.eq_ignore_ascii_case(device_udid));
    if authorized_for_device {
        Some(info)
    } else {
        None
    }
}

/// Packages a live `.app` bundle directory into a clean unsigned `.ipa` so the app can re-sign itself.
pub fn package_app_bundle_to_ipa(
    bundle_dir: &Path,
    dest_ipa: &Path,
    strip_team_suffix: Option<&str>,
) -> Result<(), String> {
    let info_path = bundle_dir.join("Info.plist");
    if dest_ipa.exists() {
        if let (Ok(ipa_meta), Ok(info_meta)) = (
            std::fs::metadata(dest_ipa),
            std::fs::metadata(&info_path),
        ) {
            if let (Ok(ipa_mod), Ok(info_mod)) = (ipa_meta.modified(), info_meta.modified()) {
                if ipa_mod >= info_mod && ipa_meta.len() > 1024 {
                    return Ok(());
                }
            }
        }
    }

    if let Some(parent) = dest_ipa.parent() {
        std::fs::create_dir_all(parent)
            .map_err(|e| format!("Không thể tạo thư mục đóng gói IPA: {e}"))?;
    }

    let bundle_name = bundle_dir
        .file_name()
        .and_then(|n| n.to_str())
        .filter(|n| n.ends_with(".app"))
        .unwrap_or("Runner.app");
    let root_zip_prefix = format!("Payload/{bundle_name}");

    let tmp_ipa = dest_ipa.with_extension("ipa.tmp");
    let file = File::create(&tmp_ipa)
        .map_err(|e| format!("Không thể tạo file IPA tạm: {e}"))?;
    let mut writer = zip::ZipWriter::new(file);

    write_dir_to_zip(
        &mut writer,
        bundle_dir,
        bundle_dir,
        &root_zip_prefix,
        strip_team_suffix,
    )?;

    writer
        .finish()
        .map_err(|e| format!("Lỗi hoàn tất nén IPA: {e}"))?;
    std::fs::rename(&tmp_ipa, dest_ipa)
        .map_err(|e| format!("Lỗi lưu file IPA đã đóng gói: {e}"))?;
    Ok(())
}

fn write_dir_to_zip(
    writer: &mut zip::ZipWriter<File>,
    bundle_root: &Path,
    current_dir: &Path,
    zip_prefix: &str,
    strip_team_suffix: Option<&str>,
) -> Result<(), String> {
    let entries = std::fs::read_dir(current_dir)
        .map_err(|e| format!("Lỗi đọc bundle thư mục {}: {e}", current_dir.display()))?;

    for entry in entries {
        let entry = entry.map_err(|e| format!("Lỗi đọc mục trong bundle: {e}"))?;
        let path = entry.path();
        let file_name = entry.file_name();
        let name_str = file_name.to_string_lossy();
        let rel = path.strip_prefix(bundle_root).unwrap_or(&path);

        if name_str == "_CodeSignature" || name_str == "SC_Info" {
            continue;
        }
        if rel == Path::new("embedded.mobileprovision") {
            continue;
        }

        let file_type = entry
            .file_type()
            .map_err(|e| format!("Lỗi đọc loại file: {e}"))?;
        if file_type.is_symlink() {
            continue;
        }

        let zip_name = format!("{zip_prefix}/{name_str}");
        if file_type.is_dir() {
            write_dir_to_zip(writer, bundle_root, &path, &zip_name, strip_team_suffix)?;
            continue;
        }

        let mut options = SimpleFileOptions::default();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            if let Ok(meta) = entry.metadata() {
                options = options.unix_permissions(meta.permissions().mode());
            }
        }

        writer
            .start_file(&zip_name, options)
            .map_err(|e| format!("Lỗi thêm mục ZIP {zip_name}: {e}"))?;

        let mut bytes = std::fs::read(&path)
            .map_err(|e| format!("Lỗi đọc file bundle {}: {e}", path.display()))?;

        if rel == Path::new("Info.plist") {
            if let Some(team_id) = strip_team_suffix {
                bytes = strip_team_suffix_in_info_plist(&bytes, team_id).unwrap_or(bytes);
            }
        }

        writer
            .write_all(&bytes)
            .map_err(|e| format!("Lỗi ghi dữ liệu ZIP {zip_name}: {e}"))?;
    }
    Ok(())
}

fn strip_team_suffix_in_info_plist(bytes: &[u8], team_id: &str) -> Option<Vec<u8>> {
    let mut dict = plist::from_bytes::<Dictionary>(bytes).ok()?;
    let current_id = dict.get("CFBundleIdentifier")?.as_string()?.to_string();
    let suffix = format!(".{team_id}");
    let stripped = current_id.strip_suffix(&suffix)?.to_string();
    dict.insert("CFBundleIdentifier".to_string(), Value::String(stripped));
    let mut out = Vec::new();
    plist::to_writer_binary(&mut out, &dict).ok()?;
    Some(out)
}

pub fn read_app_info_dict(bytes: &[u8]) -> Result<Dictionary, String> {
    plist::from_bytes(bytes).map_err(|e| format!("Lỗi đọc Info.plist: {e}"))
}

pub fn extract_app_name(dict: &Dictionary) -> String {
    dict.get("CFBundleDisplayName")
        .and_then(Value::as_string)
        .or_else(|| dict.get("CFBundleName").and_then(Value::as_string))
        .unwrap_or("Unknown App")
        .to_string()
}

pub fn extract_bundle_id(dict: &Dictionary) -> Result<String, String> {
    dict.get("CFBundleIdentifier")
        .and_then(Value::as_string)
        .map(ToString::to_string)
        .ok_or_else(|| "Info.plist thiếu CFBundleIdentifier".to_string())
}

pub fn extract_version(dict: &Dictionary) -> String {
    dict.get("CFBundleShortVersionString")
        .and_then(Value::as_string)
        .or_else(|| dict.get("CFBundleVersion").and_then(Value::as_string))
        .unwrap_or("1.0")
        .to_string()
}

pub fn extract_icon_to_file(ipa_path: &Path, dest: &Path) -> Option<String> {
    let file = File::open(ipa_path).ok()?;
    let mut archive = ZipArchive::new(file).ok()?;

    let mut info_plist_name: Option<String> = None;
    let mut app_dir_prefix: Option<String> = None;
    for i in 0..archive.len() {
        let entry = archive.by_index(i).ok()?;
        let name = entry.name();
        if let Some((prefix, rest)) = split_app_bundle_entry(name) {
            if rest == "Info.plist" {
                info_plist_name = Some(name.to_string());
                app_dir_prefix = Some(prefix.to_string());
                break;
            }
        }
    }

    let info_bytes = read_zip_entry_bytes(&mut archive, &info_plist_name?).ok()?;
    let info_dict = read_app_info_dict(&info_bytes).ok()?;
    let icon_bytes = extract_best_icon_from_zip(&mut archive, &app_dir_prefix?, &info_dict)?;

    if let Some(parent) = dest.parent() {
        std::fs::create_dir_all(parent).ok()?;
    }
    std::fs::write(dest, &icon_bytes).ok()?;
    Some(dest.to_string_lossy().to_string())
}

fn split_app_bundle_entry(entry_name: &str) -> Option<(&str, &str)> {
    let after_payload = entry_name.strip_prefix("Payload/")?;
    let slash_idx = after_payload.find('/')?;
    let app_folder = &after_payload[..slash_idx];
    if !app_folder.ends_with(".app") {
        return None;
    }
    let prefix_len = "Payload/".len() + slash_idx + 1;
    Some((&entry_name[..prefix_len], &entry_name[prefix_len..]))
}

fn read_zip_entry_bytes(archive: &mut ZipArchive<File>, entry_name: &str) -> Result<Vec<u8>, String> {
    let mut entry = archive
        .by_name(entry_name)
        .map_err(|e| format!("Không thể đọc {entry_name}: {e}"))?;
    let mut buf = Vec::with_capacity(entry.size().min(16 * 1024 * 1024) as usize);
    entry
        .read_to_end(&mut buf)
        .map_err(|e| format!("Lỗi đọc dữ liệu {entry_name}: {e}"))?;
    Ok(buf)
}

fn extract_best_icon_from_zip(
    archive: &mut ZipArchive<File>,
    app_prefix: &str,
    info_dict: &Dictionary,
) -> Option<Vec<u8>> {
    let mut candidate_prefixes = Vec::new();
    if let Some(icon_files) = info_dict
        .get("CFBundleIcons")
        .and_then(Value::as_dictionary)
        .and_then(|d| d.get("CFBundlePrimaryIcon"))
        .and_then(Value::as_dictionary)
        .and_then(|d| d.get("CFBundleIconFiles"))
        .and_then(Value::as_array)
    {
        for item in icon_files {
            if let Some(s) = item.as_string() {
                candidate_prefixes.push(s.to_string());
            }
        }
    }

    let mut matches: Vec<(u64, String)> = Vec::new();
    for i in 0..archive.len() {
        let Ok(entry) = archive.by_index(i) else {
            continue;
        };
        let name = entry.name();
        let Some(rel) = name.strip_prefix(app_prefix) else {
            continue;
        };
        if rel.contains('/') || !rel.to_ascii_lowercase().ends_with(".png") {
            continue;
        }
        let matches_declared = candidate_prefixes
            .iter()
            .any(|p| rel.starts_with(p.as_str()));
        let matches_default = rel.starts_with("AppIcon") || rel.starts_with("Icon");
        if matches_declared || matches_default {
            matches.push((entry.size(), name.to_string()));
        }
    }

    // Prefer the largest PNG (usually 120x120 or 180x180) that decodes as standard PNG.
    matches.sort_by(|a, b| b.0.cmp(&a.0));
    for (_, entry_name) in matches {
        if let Ok(raw) = read_zip_entry_bytes(archive, &entry_name) {
            if let Some(clean_png) = normalize_png(&raw) {
                return Some(clean_png);
            }
        }
    }
    None
}

/// Converts Apple proprietary CgBI PNG icons (found in Xcode-built IPAs) into standard PNGs.
fn normalize_png(data: &[u8]) -> Option<Vec<u8>> {
    if data.len() < 24 || &data[..8] != PNG_SIG {
        return None;
    }
    if &data[12..16] != b"CgBI" {
        return Some(data.to_vec());
    }
    convert_cgbi_to_png(data)
}

fn convert_cgbi_to_png(data: &[u8]) -> Option<Vec<u8>> {
    let mut pos = 8usize;
    let mut ihdr: Option<Vec<u8>> = None;
    let mut idat_raw = Vec::new();
    let mut other_chunks: Vec<(&[u8], &[u8])> = Vec::new();

    while pos + 12 <= data.len() {
        let len = u32::from_be_bytes(data[pos..pos + 4].try_into().ok()?) as usize;
        let kind = &data[pos + 4..pos + 8];
        let body_start = pos + 8;
        let body_end = body_start.checked_add(len)?;
        let crc_end = body_end.checked_add(4)?;
        if crc_end > data.len() {
            return None;
        }
        let body = &data[body_start..body_end];
        match kind {
            b"CgBI" => {}
            b"IHDR" => ihdr = Some(body.to_vec()),
            b"IDAT" => idat_raw.extend_from_slice(body),
            b"IEND" => break,
            _ => other_chunks.push((kind, body)),
        }
        pos = crc_end;
    }

    let ihdr_bytes = ihdr?;
    if ihdr_bytes.len() < 13 {
        return None;
    }
    let width = u32::from_be_bytes(ihdr_bytes[0..4].try_into().ok()?) as usize;
    let height = u32::from_be_bytes(ihdr_bytes[4..8].try_into().ok()?) as usize;
    let bit_depth = ihdr_bytes[8];
    let color_type = ihdr_bytes[9];
    let interlace = ihdr_bytes[12];
    if width == 0 || height == 0 || bit_depth != 8 || interlace != 0 {
        return None;
    }
    let bpp = match color_type {
        6 => 4usize, // RGBA
        2 => 3usize, // RGB
        _ => return None,
    };

    let mut decoder = DeflateDecoder::new(&idat_raw[..]);
    let mut raw_scanlines = Vec::new();
    decoder.read_to_end(&mut raw_scanlines).ok()?;

    let stride = width.checked_mul(bpp)?;
    let expected = height.checked_mul(stride + 1)?;
    if raw_scanlines.len() < expected {
        return None;
    }

    let mut prev_row = vec![0u8; stride];
    let mut out_scanlines = Vec::with_capacity(expected);

    for y in 0..height {
        let row_start = y * (stride + 1);
        let filter = raw_scanlines[row_start];
        let src = &raw_scanlines[row_start + 1..row_start + 1 + stride];
        let mut curr = vec![0u8; stride];

        for i in 0..stride {
            let left = if i >= bpp { curr[i - bpp] } else { 0 };
            let up = prev_row[i];
            let up_left = if i >= bpp { prev_row[i - bpp] } else { 0 };
            let recon = match filter {
                0 => src[i],
                1 => src[i].wrapping_add(left),
                2 => src[i].wrapping_add(up),
                3 => src[i].wrapping_add(((u16::from(left) + u16::from(up)) / 2) as u8),
                4 => src[i].wrapping_add(paeth_predictor(left, up, up_left)),
                _ => return None,
            };
            curr[i] = recon;
        }
        prev_row.copy_from_slice(&curr);

        // Emit filter-0 scanline with BGRA/BGR converted to straight RGBA/RGB.
        out_scanlines.push(0);
        for px in curr.chunks_exact(bpp) {
            if bpp == 4 {
                let (b, g, r, a) = (px[0], px[1], px[2], px[3]);
                if a > 0 && a < 255 {
                    let a16 = u16::from(a);
                    out_scanlines.push(((u16::from(r) * 255) / a16).min(255) as u8);
                    out_scanlines.push(((u16::from(g) * 255) / a16).min(255) as u8);
                    out_scanlines.push(((u16::from(b) * 255) / a16).min(255) as u8);
                    out_scanlines.push(a);
                } else {
                    out_scanlines.extend_from_slice(&[r, g, b, a]);
                }
            } else {
                out_scanlines.extend_from_slice(&[px[2], px[1], px[0]]);
            }
        }
    }

    let mut encoder = ZlibEncoder::new(Vec::new(), Compression::fast());
    encoder.write_all(&out_scanlines).ok()?;
    let compressed = encoder.finish().ok()?;

    let mut out = Vec::with_capacity(compressed.len() + 128);
    out.extend_from_slice(PNG_SIG);
    write_png_chunk(&mut out, b"IHDR", &ihdr_bytes);
    for (kind, body) in other_chunks {
        write_png_chunk(&mut out, kind, body);
    }
    write_png_chunk(&mut out, b"IDAT", &compressed);
    write_png_chunk(&mut out, b"IEND", &[]);
    Some(out)
}

fn paeth_predictor(a: u8, b: u8, c: u8) -> u8 {
    let a = i32::from(a);
    let b = i32::from(b);
    let c = i32::from(c);
    let p = a + b - c;
    let pa = (p - a).abs();
    let pb = (p - b).abs();
    let pc = (p - c).abs();
    if pa <= pb && pa <= pc {
        a as u8
    } else if pb <= pc {
        b as u8
    } else {
        c as u8
    }
}

fn write_png_chunk(out: &mut Vec<u8>, kind: &[u8], body: &[u8]) {
    out.extend_from_slice(&(body.len() as u32).to_be_bytes());
    out.extend_from_slice(kind);
    out.extend_from_slice(body);
    let crc = png_crc32(kind, body);
    out.extend_from_slice(&crc.to_be_bytes());
}

fn png_crc32(kind: &[u8], body: &[u8]) -> u32 {
    let mut crc = 0xFFFF_FFFFu32;
    for &b in kind.iter().chain(body.iter()) {
        crc ^= u32::from(b);
        for _ in 0..8 {
            let mask = (crc & 1).wrapping_neg();
            crc = (crc >> 1) ^ (0xEDB8_8320u32 & mask);
        }
    }
    !crc
}

fn find_subslice(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    haystack.windows(needle.len()).position(|w| w == needle)
}

fn plist_date_to_epoch(date: plist::Date) -> i64 {
    let sys_time: SystemTime = date.into();
    sys_time
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::str::FromStr;

    #[test]
    fn parses_mobileprovision_plist_payload_and_dev_cert_cn() {
        let mut cert = Certificate::from_der(isideload::sideload::cert_identity::APPLE_WWDR_G3_CERTIFICATE_DER)
            .expect("valid template cert");
        cert.tbs_certificate.subject = x509_cert::name::Name::from_str(
            "CN=Apple Development: ngodoan847@gmail.com (JQ6JM9Z53G)",
        )
        .expect("valid CN");
        let cert_der = x509_cert::der::Encode::to_der(&cert).expect("encode cert DER");
        let cert_b64 = BASE64_STANDARD.encode(&cert_der);

        let xml = format!(
            r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>AppIDName</key>
    <string>DemoApp</string>
    <key>CreationDate</key>
    <date>2026-11-20T00:00:00Z</date>
    <key>DeveloperCertificates</key>
    <array>
        <data>{cert_b64}</data>
    </array>
    <key>ExpirationDate</key>
    <date>2026-11-27T00:00:00Z</date>
    <key>Name</key>
    <string>iOS Team Provisioning Profile: com.example.demo.TEAM99</string>
    <key>ProvisionedDevices</key>
    <array>
        <string>00008110-000E102C1445401E</string>
    </array>
    <key>TeamIdentifier</key>
    <array>
        <string>TEAM99</string>
    </array>
    <key>TeamName</key>
    <string>Ngo Doan</string>
    <key>UUID</key>
    <string>11111111-2222-3333-4444-555555555555</string>
    <key>Entitlements</key>
    <dict>
        <key>application-identifier</key>
        <string>TEAM99.com.example.demo.TEAM99</string>
    </dict>
</dict>
</plist>"#
        );

        let mut cms_wrapped = vec![0x30, 0x82, 0x01, 0x00, 0x06, 0x09];
        cms_wrapped.extend_from_slice(xml.as_bytes());
        cms_wrapped.extend_from_slice(&[0x31, 0x00, 0x00]);

        let info = parse_mobileprovision(&cms_wrapped).expect("valid mobileprovision");
        assert_eq!(info.uuid, "11111111-2222-3333-4444-555555555555");
        assert_eq!(info.team_id, "TEAM99");
        assert_eq!(info.team_name, "Ngo Doan");
        assert_eq!(info.bundle_id_suffix, "com.example.demo.TEAM99");
        assert_eq!(
            info.developer_cert_cn.as_deref(),
            Some("Apple Development: ngodoan847@gmail.com (JQ6JM9Z53G)")
        );
        assert_eq!(info.detected_email.as_deref(), Some("ngodoan847@gmail.com"));
        assert_eq!(info.certificate_tag.as_deref(), Some("JQ6JM9Z53G"));
        assert_eq!(info.expires_at_epoch - info.created_at_epoch, 7 * 86_400);
        assert_eq!(info.provisioned_devices, vec!["00008110-000E102C1445401E"]);
        assert!(!info.provisions_all_devices);
        assert_eq!(info.developer_cert_sha256.len(), 1);
        assert_eq!(info.developer_cert_sha256[0].len(), 64);

        let entitlements =
            extract_mobileprovision_entitlements(&cms_wrapped).expect("valid entitlements");
        assert_eq!(
            entitlements
                .get("application-identifier")
                .and_then(Value::as_string),
            Some("TEAM99.com.example.demo.TEAM99")
        );
    }

    #[test]
    fn detects_presigned_ipa_matching_device_udid() {
        let temp_dir = std::env::temp_dir().join(format!("presigned_{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&temp_dir).unwrap();
        let ipa_path = temp_dir.join("presigned.ipa");

        let info_dict = plist::plist!({
            "CFBundleDisplayName": "Demo Presigned",
            "CFBundleIdentifier": "com.example.demo",
            "CFBundleShortVersionString": "1.0.0",
        });
        let mut info_bytes = Vec::new();
        info_dict.to_writer_binary(&mut info_bytes).unwrap();

        let profile_xml = r#"<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
    <key>CreationDate</key><date>2026-11-20T00:00:00Z</date>
    <key>ExpirationDate</key><date>2026-11-27T00:00:00Z</date>
    <key>Name</key><string>iOS Team Provisioning Profile: com.example.demo</string>
    <key>ProvisionedDevices</key><array><string>UDID-MATCH</string></array>
    <key>TeamIdentifier</key><array><string>TEAM99</string></array>
    <key>TeamName</key><string>Personal Team</string>
    <key>UUID</key><string>22222222-3333-4444-5555-666666666666</string>
</dict>
</plist>"#;

        {
            let file = File::create(&ipa_path).unwrap();
            let mut writer = zip::ZipWriter::new(file);
            let options = SimpleFileOptions::default();
            writer
                .start_file("Payload/Demo.app/Info.plist", options)
                .unwrap();
            writer.write_all(&info_bytes).unwrap();
            writer
                .start_file("Payload/Demo.app/_CodeSignature/CodeResources", options)
                .unwrap();
            writer.write_all(b"<plist/>").unwrap();
            writer
                .start_file("Payload/Demo.app/embedded.mobileprovision", options)
                .unwrap();
            writer.write_all(profile_xml.as_bytes()).unwrap();
            writer.finish().unwrap();
        }

        let matched = inspect_presigned_ipa_for_device(&ipa_path, "udid-match");
        assert!(matched.is_some());
        assert_eq!(matched.unwrap().team_id, "TEAM99");
        assert!(inspect_presigned_ipa_for_device(&ipa_path, "UDID-OTHER").is_none());

        std::fs::remove_dir_all(&temp_dir).unwrap();
    }

    #[test]
    fn packages_live_bundle_stripping_codesig_and_team_suffix() {
        let temp_dir = std::env::temp_dir().join(format!("pkg_test_{}", uuid::Uuid::new_v4()));
        let bundle_dir = temp_dir.join("Runner.app");
        std::fs::create_dir_all(bundle_dir.join("_CodeSignature")).unwrap();
        std::fs::write(bundle_dir.join("_CodeSignature/CodeResources"), b"sig").unwrap();
        std::fs::write(bundle_dir.join("embedded.mobileprovision"), b"prov").unwrap();
        std::fs::write(bundle_dir.join("Runner"), b"macho").unwrap();

        let info = plist::plist!({
            "CFBundleDisplayName": "IPA Auto Sign",
            "CFBundleIdentifier": "com.ndk.ipa_auto_sign.TEAM99",
            "CFBundleShortVersionString": "1.0.0",
        });
        let mut info_bytes = Vec::new();
        info.to_writer_binary(&mut info_bytes).unwrap();
        std::fs::write(bundle_dir.join("Info.plist"), &info_bytes).unwrap();

        let dest_ipa = temp_dir.join("self_app.ipa");
        package_app_bundle_to_ipa(&bundle_dir, &dest_ipa, Some("TEAM99")).unwrap();

        let meta = inspect_ipa(&dest_ipa).unwrap();
        assert_eq!(meta.name, "IPA Auto Sign");
        assert_eq!(meta.bundle_id, "com.ndk.ipa_auto_sign");
        assert!(meta.file_size_bytes > 0);

        let file = File::open(&dest_ipa).unwrap();
        let mut archive = ZipArchive::new(file).unwrap();
        let names: Vec<String> = (0..archive.len())
            .map(|i| archive.by_index(i).unwrap().name().to_string())
            .collect();
        assert!(names.contains(&"Payload/Runner.app/Runner".to_string()));
        assert!(!names.iter().any(|n| n.contains("_CodeSignature")));
        assert!(!names.iter().any(|n| n.contains("embedded.mobileprovision")));

        std::fs::remove_dir_all(&temp_dir).unwrap();
    }

    #[test]
    fn rejects_invalid_mobileprovision() {
        let err = parse_mobileprovision(b"not a profile").unwrap_err();
        assert!(err.contains("XML"));
    }

    #[test]
    fn inspects_ipa_metadata_and_icon() {
        let temp_dir = std::env::temp_dir().join(format!("ipa_test_{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&temp_dir).unwrap();
        let ipa_path = temp_dir.join("sample.ipa");

        let info_dict = plist::plist!({
            "CFBundleDisplayName": "Test Sideload",
            "CFBundleIdentifier": "com.example.sideload",
            "CFBundleShortVersionString": "2.4.1",
            "MinimumOSVersion": "15.0",
            "CFBundleIcons": {
                "CFBundlePrimaryIcon": {
                    "CFBundleIconFiles": ["AppIcon60x60"]
                }
            }
        });
        let mut info_bytes = Vec::new();
        info_dict.to_writer_binary(&mut info_bytes).unwrap();

        let mut fake_png = PNG_SIG.to_vec();
        write_png_chunk(
            &mut fake_png,
            b"IHDR",
            &[0, 0, 0, 1, 0, 0, 0, 1, 8, 6, 0, 0, 0],
        );
        write_png_chunk(&mut fake_png, b"IEND", &[]);

        {
            let file = File::create(&ipa_path).unwrap();
            let mut writer = zip::ZipWriter::new(file);
            let options = SimpleFileOptions::default();
            writer
                .start_file("Payload/Sample.app/Info.plist", options)
                .unwrap();
            writer.write_all(&info_bytes).unwrap();
            writer
                .start_file("Payload/Sample.app/AppIcon60x60@2x.png", options)
                .unwrap();
            writer.write_all(&fake_png).unwrap();
            writer.finish().unwrap();
        }

        let meta = inspect_ipa(&ipa_path).expect("inspect ipa");
        assert_eq!(meta.name, "Test Sideload");
        assert_eq!(meta.bundle_id, "com.example.sideload");
        assert_eq!(meta.version, "2.4.1");
        assert_eq!(meta.min_os_version.as_deref(), Some("15.0"));
        assert!(meta.icon_png_base64.is_some());

        std::fs::remove_dir_all(&temp_dir).unwrap();
    }

    #[test]
    fn converts_cgbi_bgra_png_to_standard_rgba_png() {
        use flate2::write::DeflateEncoder;

        let mut cgbi = PNG_SIG.to_vec();
        write_png_chunk(&mut cgbi, b"CgBI", &[0x50, 0x00, 0x20, 0x00]);
        write_png_chunk(
            &mut cgbi,
            b"IHDR",
            &[0, 0, 0, 1, 0, 0, 0, 1, 8, 6, 0, 0, 0],
        );
        // Filter=0, BGRA pixel: B=10, G=20, R=30, A=255
        let mut enc = DeflateEncoder::new(Vec::new(), Compression::fast());
        enc.write_all(&[0, 10, 20, 30, 255]).unwrap();
        let raw_deflate = enc.finish().unwrap();
        write_png_chunk(&mut cgbi, b"IDAT", &raw_deflate);
        write_png_chunk(&mut cgbi, b"IEND", &[]);

        let converted = normalize_png(&cgbi).expect("cgbi converted");
        assert_eq!(&converted[..8], PNG_SIG);
        assert_eq!(&converted[12..16], b"IHDR");
        // Extract IDAT and decompress zlib to confirm RGBA ordering [30, 20, 10, 255]
        let idat_pos = find_subslice(&converted, b"IDAT").unwrap();
        let idat_len = u32::from_be_bytes(converted[idat_pos - 4..idat_pos].try_into().unwrap()) as usize;
        let idat_body = &converted[idat_pos + 4..idat_pos + 4 + idat_len];
        let mut zdec = flate2::read::ZlibDecoder::new(idat_body);
        let mut pixels = Vec::new();
        zdec.read_to_end(&mut pixels).unwrap();
        assert_eq!(pixels, vec![0, 30, 20, 10, 255]);
    }
}
