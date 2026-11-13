/* Feed production HEV from an inherited packet socket, without /dev/net/tun. */
#include <signal.h>
#include <stdlib.h>
#include "hev-main.h"
static void stop(int signal_number) { hev_socks5_tunnel_quit(); }
int main(int argc, char **argv) {
    if (argc != 3) return 2;
    signal(SIGTERM, stop);
    signal(SIGINT, stop);
    return hev_socks5_tunnel_main_from_file(argv[1], atoi(argv[2]));
}
