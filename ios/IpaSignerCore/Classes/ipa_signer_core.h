#ifndef IPA_SIGNER_CORE_H
#define IPA_SIGNER_CORE_H

#ifdef __cplusplus
extern "C" {
#endif

char *autosign_init(void);
void autosign_free_string(char *ptr);
char *autosign_get_progress(void);
char *autosign_list_apps(const char *data_dir);
char *autosign_remove_app(const char *req_json);
char *autosign_set_auto_refresh(const char *req_json);
char *autosign_inspect_ipa(const char *ipa_path);
char *autosign_import_pairing(const char *req_json);
char *autosign_check_device(const char *req_json);
char *autosign_sync_expirations(const char *req_json);
char *autosign_auth_start(const char *req_json);
char *autosign_auth_poll(void);
char *autosign_auth_submit_2fa(const char *req_json);
char *autosign_install_ipa(const char *req_json);
char *autosign_refresh_app(const char *req_json);
char *autosign_refresh_all(const char *req_json);
char *autosign_sync_self_app(const char *req_json);
char *autosign_export_account(const char *req_json);
char *autosign_inspect_account_file(const char *file_path);
char *autosign_import_account(const char *req_json);

#ifdef __cplusplus
}
#endif

#endif /* IPA_SIGNER_CORE_H */
