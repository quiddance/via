#pragma once
#include <openconnect.h>
#include <stddef.h>

struct openconnect_info *via_connect_new(openconnect_validate_peer_cert_vfn certificate,
                                         openconnect_process_auth_form_vfn form,
                                         void *context);
void via_connect_cancel(int fd);
const unsigned char *via_network_script(size_t *length);
int via_check_interface(const char *name);
