/* net.h — POSIX socket server + packet parser.
 * No ObjC, no ARC, no autoreleasepool. Pure C.
 */

#ifndef TB_NET_H
#define TB_NET_H

#include <stdint.h>
#include <stddef.h>

/* Packet callback: called for each complete packet parsed from the stream. */
typedef void (*tb_pkt_cb)(uint8_t type, const uint8_t *payload, size_t len, void *ud);
typedef int (*tb_parser_yield_cb)(void *ud);

/* Streaming packet parser (handles fragmented TCP reads). */
struct tb_parser {
    uint8_t   *buf;
    size_t     len;     /* used bytes */
    size_t     cap;     /* allocated capacity */
    tb_pkt_cb  cb;
    void      *ud;
    uint32_t   max_packet; /* largest packet accepted; 0 = TB_MAX_PACKET_BYTES */
};

#define TB_MAX_PACKET_BYTES (64u * 1024u * 1024u)

void tb_parser_init  (struct tb_parser *p, tb_pkt_cb cb, void *ud);
void tb_parser_free  (struct tb_parser *p);
int  tb_parser_feed  (struct tb_parser *p, const uint8_t *data, size_t n);
/* Cooperative dispatch: 1 = yielded after a packet, 0 = drained, -1 = error.
 * Retains undispatched bytes; call with NULL/0 before reading more data. */
int tb_parser_feed_until(struct tb_parser *p, const uint8_t *data, size_t n,
                         tb_parser_yield_cb should_yield, void *yield_ud);

/* Server: returns listening fd (>=0) or -1 on failure. Non-blocking. */
int  tb_net_listen   (uint16_t port);

/* Receive buffer of up to 16 MiB for a parallel data connection. */
void tb_net_set_large_rcvbuf(int fd);

/* Accept one client. Returns client fd or -1. Sets non-blocking. */
int  tb_net_accept   (int server_fd);

/* Returns IP address of first bridge* interface (Thunderbolt Bridge) in buf.
 * buf size must be at least INET_ADDRSTRLEN (16) bytes. Returns 0 on success. */
int  tb_net_get_tb_ip(char *buf, size_t bufsz);

/* Returns IP address of the first non-Thunderbolt enX/ethX interface using
 * IPv4 link-local addressing (169.254/16). macOS exposes direct USB-NCM
 * Mac-to-Mac links this way. Returns 0 on success. */
int  tb_net_get_link_local_ip(char *buf, size_t bufsz);

/* Returns IP address of a likely local LAN interface (for example en0/eth0, RFC1918 IPv4).
 * buf size must be at least INET_ADDRSTRLEN (16) bytes. Returns 0 on success. */
int  tb_net_get_lan_ip(char *buf, size_t bufsz);

/* Returns RFC1918 IPv4 addresses for the physical Ethernet and Wi-Fi
 * interfaces independently. Interface roles are resolved from macOS
 * SystemConfiguration instead of assuming en0/en1 numbering. */
int  tb_net_get_ethernet_ip(char *buf, size_t bufsz);
int  tb_net_get_wifi_ip(char *buf, size_t bufsz);

/* Address classifier exposed for hardware-free unit tests. */
int  tb_net_is_link_local_ipv4(const char *host);

#endif
