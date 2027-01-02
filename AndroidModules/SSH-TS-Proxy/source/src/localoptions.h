/* sshgw (SSH TS Proxy) Dropbear build options.
 * Goal: feature parity with the Go sshgw, nothing extra exposed. */
/* Go sshgw used a 30s handshake deadline */
#define AUTH_TIMEOUT 30
/* Go sshgw rejected agent forwarding and streamlocal forwarding */
#define DROPBEAR_SVR_AGENTFWD 0
#define DROPBEAR_X11FWD 0
#define DROPBEAR_SVR_LOCALSTREAMFWD 0
#define DROPBEAR_SVR_REMOTESTREAMFWD 0
/* No motd (Go sshgw had none; -m also passed) */
#define DO_MOTD 0
/* Android PATH, same as Go sshgw session PATH */
#define DEFAULT_PATH "/data/adb/ksu/bin:/system/bin:/system/xbin:/vendor/bin:/product/bin:/usr/bin:/bin"
#define DEFAULT_ROOT_PATH "/data/adb/ksu/bin:/system/bin:/system/xbin:/vendor/bin:/product/bin:/usr/bin:/bin"
/* Fallback only; supervisor sets SSHGW_SFTP_PATH to the bundled sftp-server */
#define SFTPSERVER_PATH "/data/adb/modules/ts_ssh_gateway/bin/sftp-server"
