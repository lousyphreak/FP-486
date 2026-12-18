/* Native OS/2 transports for the shared FETCH protocol. */
#define INCL_DOS
#define INCL_DOSDEVIOCTL
#include <os2.h>
#include <string.h>
#include <types.h>
#include <sys/socket.h>

#include "link.h"

unsigned com_frames;
static HFILE com;
static DCBINFO saved;
static LINECONTROL line;

static APIRET serial(ULONG fn, void *data, ULONG size)
{
    if (fn >= ASYNC_GETBAUDRATE)
        return DosDevIOCtl(com, IOCTL_ASYNC, fn, NULL, 0, NULL, data, size, &size);
    return DosDevIOCtl(com, IOCTL_ASYNC, fn, data, size, &size, NULL, 0, NULL);
}

void com_close(void)
{
    outp(0x520, 0);
    serial(ASYNC_SETLINECTRL, &line, sizeof(line));
    serial(ASYNC_SETDCBINFO, &saved, sizeof(saved));
    DosClose(com);
}

const char *com_open(void)
{
    DCBINFO dcb;
    RXQUEUE rx;
    LINECONTROL binary = { 8, 0, 0, 0 };
    ULONG action;
    if (DosOpen("COM1", &com, &action, 0, 0, OPEN_ACTION_OPEN_IF_EXISTS,
                OPEN_ACCESS_READWRITE | OPEN_SHARE_DENYREADWRITE | OPEN_FLAGS_FAIL_ON_ERROR, NULL))
        return "Cannot open COM1";
    if (serial(ASYNC_GETINQUECOUNT, &rx, sizeof(rx)) ||
        serial(ASYNC_GETDCBINFO, &saved, sizeof(saved)) ||
        serial(ASYNC_GETLINECTRL, &line, sizeof(line))) {
        DosClose(com);
        return "Cannot query COM1";
    }
    com_frames = rx.cb / FRAME_MAX;
    if (!com_frames)
        com_frames = 1;
    dcb = saved;
    dcb.fbCtlHndShake = MODE_DTR_CONTROL;
    dcb.fbFlowReplace = MODE_RTS_CONTROL;
    /* Block until the requested frame bytes arrive or the line goes
     * quiet. Polling once per OS/2 time slice overruns COM.SYS. */
    dcb.fbTimeout = MODE_READ_TIMEOUT;
    dcb.usReadTimeout = 2;
    dcb.usWriteTimeout = 100;
    if (serial(ASYNC_SETLINECTRL, &binary, sizeof(binary)) ||
        serial(ASYNC_SETDCBINFO, &dcb, sizeof(dcb))) {
        com_close();
        return "Cannot configure COM1";
    }
    outp(0x520, 3);
    return NULL;
}

void com_send(const u8 *frame, unsigned length)
{
    ULONG sent;
    DosWrite(com, (PVOID)frame, length, &sent);
}

unsigned com_burst(u8 *buffer, unsigned max)
{
    ULONG got = 0;
    DosRead(com, buffer, max, &got);
    return got;
}

/* Warp Connect's original 32-bit sockets API. SELECT takes an array of
 * descriptors and a timeout in milliseconds. TCP/IP is optional on Warp. */
static HMODULE sockets;
static int sock = -1, known;
/* SO32DLL uses the BSD 4.3 layout. Watcom's sockaddr_in has the
 * later one-byte length and one-byte family in place of this USHORT. */
struct warp_address {
    USHORT family, port;
    ULONG address;
    UCHAR zero[8];
};
static struct warp_address server;
static int (APIENTRY *init)(void);
static int (APIENTRY *open_udp)(int, int, int);
static int (APIENTRY *option)(int, int, int, const void *, int);
static int (APIENTRY *wait_read)(int *, int, int, int, long);
static int (APIENTRY *receive)(int, void *, int, int, struct warp_address *, int *);
static int (APIENTRY *transmit)(int, const void *, int, int, struct warp_address *, int);
static int (APIENTRY *close_udp)(int);

int net_server(const char *text)
{
    (void)text;
    return 0;
}

static void net_close(void)
{
    if (sock != -1)
        close_udp(sock);
    sock = -1;
    if (sockets)
        DosFreeModule(sockets);
    sockets = 0;
}

static const char *net_open(void)
{
    char error[128];
    int yes = 1;
    if (DosLoadModule(error, sizeof(error), "SO32DLL", &sockets))
        return "TCP/IP is not installed";
#define LOAD(name, func) DosQueryProcAddr(sockets, 0, name, (PFN *)&func)
    if (LOAD("SOCK_INIT", init) || LOAD("SOCKET", open_udp) || LOAD("SETSOCKOPT", option) ||
        LOAD("SELECT", wait_read) || LOAD("RECVFROM", receive) || LOAD("SENDTO", transmit) ||
        LOAD("SOCLOSE", close_udp) || init() ||
        (sock = open_udp(AF_INET, SOCK_DGRAM, 0)) < 0 ||
        option(sock, SOL_SOCKET, SO_BROADCAST, &yes, sizeof(yes))) {
        net_close();
        return "Cannot open UDP";
    }
#undef LOAD
    memset(&server, 0, sizeof(server));
    server.family = AF_INET;
    server.port = (4860 >> 8) | ((4860 & 255) << 8);
    server.address = 0xffffffffUL;
    known = 0;
    return NULL;
}

static void net_send(const u8 *frame, unsigned length)
{
    transmit(sock, frame, length, 0, &server, sizeof(server));
}

static unsigned net_poll(u8 *frame)
{
    struct warp_address from;
    int fd = sock, len = sizeof(from), n;
    if (wait_read(&fd, 1, 0, 0, 20) <= 0)
        return 0;
    n = receive(sock, frame, FRAME_MAX, 0, &from, &len);
    if (n <= 0 || !frame_check(frame, n) || !(frame[2] & 0x80))
        return 0;
    if (known && server.address != from.address)
        return 0;
    server = from;
    known = 1;
    return n;
}

const struct link net_link = { "the network", 4, net_open, net_close, net_send, net_poll };
