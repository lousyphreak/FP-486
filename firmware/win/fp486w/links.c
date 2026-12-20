/* FETCH's ways to the PC through Windows: its sockets, and its COM1 driver
 * with the board's 3 Mbaud rate (usblink.c frames what comes in). */
#include <windows.h>
#include <winsock.h>
#include <stdio.h>
#include <string.h>

#include "link.h"
#include "ntp.h"

/* ---- The network ------------------------------------------------------------- */

enum { PORT = 4860 };

/* wsock32.dll is there only with Windows' TCP/IP: not linked, but looked up. */
static struct {
    int (PASCAL *startup)(WORD, LPWSADATA);
    int (PASCAL *cleanup)(void);
    SOCKET (PASCAL *socket)(int, int, int);
    int (PASCAL *bind)(SOCKET, const struct sockaddr *, int);
    int (PASCAL *setsockopt)(SOCKET, int, int, const char *, int);
    int (PASCAL *ioctlsocket)(SOCKET, long, u_long *);
    int (PASCAL *sendto)(SOCKET, const char *, int, int, const struct sockaddr *, int);
    int (PASCAL *recvfrom)(SOCKET, char *, int, int, struct sockaddr *, int *);
    int (PASCAL *select)(int, fd_set *, fd_set *, fd_set *, const struct timeval *);
    int (PASCAL *closesocket)(SOCKET);
    struct hostent FAR *(PASCAL *gethostbyname)(const char *);
} ws;
static const char *const names[] = {
    "WSAStartup", "WSACleanup", "socket", "bind", "setsockopt", "ioctlsocket", "sendto", "recvfrom", "select",
    "closesocket", "gethostbyname"
};
static HINSTANCE dll;
static SOCKET s = INVALID_SOCKET;
static struct sockaddr_in server;
static int server_known;

/* FETCH /S, which the window does not offer. */
int net_server(const char *text)
{
    (void)text;
    return 0;
}

static u16 swap16(unsigned v)
{
    return (u16)((v & 0xff) << 8 | v >> 8);
}

static void net_close(void)
{
    if (s != INVALID_SOCKET)
        ws.closesocket(s);
    s = INVALID_SOCKET;
    if (dll) {
        ws.cleanup();
        FreeLibrary(dll);
    }
    dll = NULL;
}

/* Windows' sockets, if it has TCP/IP: 1, or 0. */
static int ws_load(void)
{
    WSADATA data;
    FARPROC *p = (FARPROC *)&ws;
    unsigned i;
    dll = LoadLibrary("WSOCK32.DLL");
    for (i = 0; dll && i < sizeof(names) / sizeof(names[0]); i++)
        if ((p[i] = GetProcAddress(dll, names[i])) == NULL) {
            FreeLibrary(dll);
            dll = NULL;
        }
    if (dll && ws.startup(0x0101, &data)) {
        FreeLibrary(dll);
        dll = NULL;
    }
    return dll != NULL;
}

static const char *net_open(void)
{
    struct sockaddr_in here;
    u_long on = 1;
    int yes = 1, room = 65535;
    if (!ws_load())
        return "Windows has no TCP/IP";
    s = ws.socket(AF_INET, SOCK_DGRAM, 0);
    memset(&here, 0, sizeof(here));
    here.sin_family = AF_INET;
    here.sin_port = swap16(PORT);
    if (s == INVALID_SOCKET || ws.bind(s, (struct sockaddr *)&here, sizeof(here))) {
        net_close();
        return "port 4860 is taken";
    }
    ws.setsockopt(s, SOL_SOCKET, SO_BROADCAST, (char *)&yes, sizeof(yes));
    /* Room for the two windows of blocks asked for at a time. */
    while (room >= 8192 && ws.setsockopt(s, SOL_SOCKET, SO_RCVBUF, (char *)&room, sizeof(room)))
        room /= 2;
    ws.ioctlsocket(s, FIONBIO, &on);
    memset(&server, 0, sizeof(server));
    server.sin_family = AF_INET;
    server.sin_port = swap16(PORT);
    server.sin_addr.s_addr = 0xffffffffu;
    server_known = 0;
    return NULL;
}

static void net_send(const u8 *frame, unsigned length)
{
    ws.sendto(s, (const char *)frame, (int)length, 0, (struct sockaddr *)&server, sizeof(server));
}

static unsigned net_poll(u8 *frame)
{
    static u8 data[FRAME_MAX];
    struct sockaddr_in from;
    struct timeval wait;
    fd_set set;
    int size = sizeof(from), n = ws.recvfrom(s, (char *)data, sizeof(data), 0, (struct sockaddr *)&from, &size);
    if (n <= 0) {
        FD_ZERO(&set);
        FD_SET(s, &set);
        wait.tv_sec = 0;
        wait.tv_usec = 20000;
        if (ws.select(0, &set, NULL, NULL, &wait) <= 0)
            return 0;
        size = sizeof(from);
        n = ws.recvfrom(s, (char *)data, sizeof(data), 0, (struct sockaddr *)&from, &size);
    }
    /* Windows gives this socket its own broadcasts too: only answers count. */
    if (n <= 0 || !(n = (int)frame_check(data, (unsigned)n)) || !(data[2] & 0x80))
        return 0;
    if (!server_known) {
        server = from;
        server_known = 1;
    } else if (from.sin_addr.s_addr != server.sin_addr.s_addr)
        return 0;
    memcpy(frame, data, (unsigned)n);
    return (unsigned)n;
}

const struct link net_link = { "the network", 4, net_open, net_close, net_send, net_poll };

/* ---- The time ------------------------------------------------------------------------ */

const char *net_time(const char *server, struct ntp_time *t)
{
    struct hostent FAR *host;
    struct sockaddr_in to;
    const char *error = "the time server does not answer";
    unsigned i, attempt;
    if (!ws_load())
        return "Windows has no TCP/IP";
    host = ws.gethostbyname(server);
    if (!host || host->h_addrtype != AF_INET || host->h_length != 4 || !host->h_addr_list[0]) {
        net_close();
        return "the time server's name is unknown";
    }
    s = ws.socket(AF_INET, SOCK_DGRAM, 0);
    for (i = 0; s != INVALID_SOCKET && error && i < 4 && host->h_addr_list[i]; i++) {
        memset(&to, 0, sizeof(to));
        to.sin_family = AF_INET;
        to.sin_port = swap16(NTP_PORT);
        memcpy(&to.sin_addr, host->h_addr_list[i], 4);
        for (attempt = 0; error && attempt < 2; attempt++) {
            u8 packet[NTP_SIZE + 16], cookie[8];
            DWORD sent = GetTickCount(), now;
            put_le32(cookie, sent ^ 0x5eed1234u);
            put_le32(cookie + 4, (GetTickCount() * 2654435761u) | 1);
            ntp_request(packet, cookie);
            ws.sendto(s, (const char *)packet, NTP_SIZE, 0, (struct sockaddr *)&to, sizeof(to));
            while ((now = GetTickCount()) - sent < 2000) {
                struct sockaddr_in from;
                struct timeval wait;
                fd_set set;
                int size = sizeof(from), n;
                FD_ZERO(&set);
                FD_SET(s, &set);
                wait.tv_sec = 0;
                wait.tv_usec = 100000;
                if (ws.select(0, &set, NULL, NULL, &wait) <= 0)
                    continue;
                n = ws.recvfrom(s, (char *)packet, sizeof(packet), 0, (struct sockaddr *)&from, &size);
                now = GetTickCount();
                if (n <= 0 || from.sin_addr.s_addr != to.sin_addr.s_addr ||
                    !ntp_answer(packet, (unsigned)n, cookie, t))
                    continue;
                /* As of half the round trip ago, in BIOS ticks. */
                t->ticks = BIOS_TICKS - (now - sent) / 2 * 182 / 10000;
                memcpy(t->address, &from.sin_addr, 4);
                error = NULL;
                break;
            }
        }
    }
    net_close();
    return error;
}

/* ---- COM1 -------------------------------------------------------------------------- */

enum { COM_RATE = 0x520, RATE_3M = 3 };
static HANDLE com = INVALID_HANDLE_VALUE;

const char *com_open(void)
{
    DCB dcb;
    COMMTIMEOUTS t;
    com = CreateFile("COM1", GENERIC_READ | GENERIC_WRITE, 0, NULL, OPEN_EXISTING, 0, NULL);
    if (com == INVALID_HANDLE_VALUE)
        return GetLastError() == ERROR_ACCESS_DENIED ? "another program has COM1" : "Windows has no COM1";
    SetupComm(com, 80000, 4096);
    memset(&dcb, 0, sizeof(dcb));
    dcb.DCBlength = sizeof(dcb);
    GetCommState(com, &dcb);
    dcb.BaudRate = CBR_115200;
    dcb.fBinary = TRUE;
    dcb.fParity = dcb.fOutX = dcb.fInX = dcb.fNull = dcb.fErrorChar = dcb.fAbortOnError = FALSE;
    dcb.fOutxCtsFlow = dcb.fOutxDsrFlow = dcb.fDsrSensitivity = FALSE;
    dcb.fDtrControl = DTR_CONTROL_ENABLE;
    dcb.fRtsControl = RTS_CONTROL_ENABLE;
    dcb.ByteSize = 8;
    dcb.Parity = NOPARITY;
    dcb.StopBits = ONESTOPBIT;
    /* What is there at once; com_burst waits for more. */
    memset(&t, 0, sizeof(t));
    t.ReadIntervalTimeout = MAXDWORD;
    if (!SetCommState(com, &dcb) || !SetCommTimeouts(com, &t)) {
        CloseHandle(com);
        com = INVALID_HANDLE_VALUE;
        return "COM1 cannot be set up";
    }
    PurgeComm(com, PURGE_RXCLEAR | PURGE_TXCLEAR);
    outp(COM_RATE, RATE_3M);
    return NULL;
}

void com_close(void)
{
    if (com == INVALID_HANDLE_VALUE)
        return;
    FlushFileBuffers(com);
    /* Setting the rate writes the divisor, which ends the fast one. */
    outp(COM_RATE, 0);
    CloseHandle(com);
    com = INVALID_HANDLE_VALUE;
}

void com_send(const u8 *frame, unsigned length)
{
    DWORD put;
    WriteFile(com, frame, length, &put, NULL);
}

unsigned com_burst(u8 *buffer, unsigned max)
{
    DWORD got = 0, errors;
    COMSTAT state;
    if (!ReadFile(com, buffer, max, &got, NULL))
        ClearCommError(com, &errors, &state);
    if (!got) {
        Sleep(2);
        ReadFile(com, buffer, max, &got, NULL);
    }
    return got;
}
