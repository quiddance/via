#include "CViaOpenConnect.h"
#include <dlfcn.h>
#include <errno.h>
#include <ifaddrs.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static void discard_progress(void *context, int level, const char *format, ...)
{
    (void)context;
    (void)level;
    (void)format;
}

static pthread_once_t initialized = PTHREAD_ONCE_INIT;
static int initialization_error;

static void initialize(void)
{
    // The bundled TLS libraries must not load configuration or modules from Homebrew.
    setenv("GNUTLS_SYSTEM_PRIORITY_FILE", "/dev/null", 1);
    setenv("P11_KIT_NO_USER_CONFIG", "1", 1);
    typedef void (*override_files)(const char *, const char *, const char *, const char *, const char *);
    override_files override = (override_files)dlsym(RTLD_DEFAULT, "p11_kit_override_system_files");
    if (!override) {
        initialization_error = ENOTSUP;
        return;
    }
    override("/dev/null", "/dev/null", "/var/empty", "/var/empty", "/var/empty");
    initialization_error = openconnect_init_ssl();
}

struct openconnect_info *via_connect_new(openconnect_validate_peer_cert_vfn certificate,
                                         openconnect_process_auth_form_vfn form,
                                         void *context)
{
    pthread_once(&initialized, initialize);
    if (initialization_error)
        return NULL;
    return openconnect_vpninfo_new("Via", certificate, NULL, form, discard_progress, context);
}

void via_connect_cancel(int fd)
{
    const char command = OC_CMD_CANCEL;
    (void)write(fd, &command, 1);
}

const unsigned char *via_network_script(size_t *length)
{
    static const unsigned char script[] = {
#include "via_vpnc_script.inc"
    };
    *length = sizeof(script);
    return script;
}

int via_check_interface(const char *name)
{
    struct ifaddrs *addresses;
    if (!name || getifaddrs(&addresses))
        return 0;
    int configured = 0;
    for (struct ifaddrs *entry = addresses; entry; entry = entry->ifa_next) {
        if (entry->ifa_addr && !strcmp(name, entry->ifa_name) &&
            (entry->ifa_addr->sa_family == AF_INET || entry->ifa_addr->sa_family == AF_INET6)) {
            configured = 1;
            break;
        }
    }
    freeifaddrs(addresses);
    return configured;
}
