#import "IpaSignerForceLink.h"
#import "ipa_signer_core.h"

@implementation IpaSignerForceLink

+ (const void * _Nullable const * _Nonnull)exportedSymbols {
    static const void * const symbols[] = {
        (const void *)&autosign_init,
        (const void *)&autosign_free_string,
        (const void *)&autosign_get_progress,
        (const void *)&autosign_list_apps,
        (const void *)&autosign_remove_app,
        (const void *)&autosign_set_auto_refresh,
        (const void *)&autosign_inspect_ipa,
        (const void *)&autosign_import_pairing,
        (const void *)&autosign_check_device,
        (const void *)&autosign_sync_expirations,
        (const void *)&autosign_auth_start,
        (const void *)&autosign_auth_poll,
        (const void *)&autosign_auth_submit_2fa,
        (const void *)&autosign_install_ipa,
        (const void *)&autosign_refresh_app,
        (const void *)&autosign_refresh_all,
        (const void *)&autosign_sync_self_app,
        (const void *)&autosign_export_account,
        (const void *)&autosign_inspect_account_file,
        (const void *)&autosign_import_account,
        NULL
    };
    return symbols;
}

@end
