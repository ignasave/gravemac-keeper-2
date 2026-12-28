/* Shim for Wine 7.7's nsiproxy.so on recent macOS.
 *
 * The net.inet.tcp.pcblist sysctl only returns the calling process's own
 * sockets there, so GetExtendedTcpTable() comes back empty. Steam uses that
 * table to check that its UI connection comes from steamwebhelper, and rejects
 * it otherwise. Rebuild the list from libproc, which still works for processes
 * of the same user. soi_pcb is truncated because xtcpcb only holds 32 bits. */
#include <dlfcn.h>
#include <errno.h>
#include <libproc.h>
#include <netinet/in.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socketvar.h>
#include <sys/sysctl.h>
#include <unistd.h>
#include <netinet/in_pcb.h>
#include <netinet/tcp_var.h>

static void *sym(const char *n) { return dlsym(dlopen("/usr/lib/system/libsystem_kernel.dylib", RTLD_LAZY), n); }
static void *symc(const char *n) { return dlsym(dlopen("/usr/lib/system/libsystem_c.dylib", RTLD_LAZY), n); }

int proc_pidfdinfo(int pid, int fd, int flavor, void *buf, int size) {
    static int (*real)(int, int, int, void *, int);
    if (!real && !(real = sym("proc_pidfdinfo"))) return 0;
    int r = real(pid, fd, flavor, buf, size);
    if (flavor == PROC_PIDFDSOCKETINFO && r >= (int)sizeof(struct socket_fdinfo)) {
        struct socket_fdinfo *s = buf;
        s->psi.soi_pcb = (uint32_t)s->psi.soi_pcb;
    }
    return r;
}

static char *build(size_t *len) {
    size_t cap = 1024, n = 0;
    struct xtcpcb *rows = malloc(cap * sizeof(*rows));
    static pid_t pids[8192];
    int np = proc_listpids(PROC_UID_ONLY, getuid(), pids, sizeof(pids)) / (int)sizeof(pid_t);
    for (int i = 0; rows && i < np; i++) {
        int sz = pids[i] ? proc_pidinfo(pids[i], PROC_PIDLISTFDS, 0, NULL, 0) : 0;
        if (sz <= 0) continue;
        struct proc_fdinfo *f = malloc(sz);
        if (!f) continue;
        sz = proc_pidinfo(pids[i], PROC_PIDLISTFDS, 0, f, sz);
        for (int j = 0; j < sz / (int)sizeof(*f); j++) {
            struct socket_fdinfo s;
            if (f[j].proc_fdtype != PROX_FDTYPE_SOCKET) continue;
            if (proc_pidfdinfo(pids[i], f[j].proc_fd, PROC_PIDFDSOCKETINFO, &s, sizeof(s)) < (int)sizeof(s)) continue;
            if (s.psi.soi_kind != SOCKINFO_TCP) continue;
            uint32_t pcb = (uint32_t)s.psi.soi_pcb;
            size_t k = 0;
            while (k < n && (uint32_t)rows[k].xt_socket.so_pcb != pcb) k++;
            if (k < n) continue; /* fd shared with wineserver or a child */
            if (n == cap) {
                struct xtcpcb *t = realloc(rows, 2 * cap * sizeof(*rows));
                if (!t) break;
                rows = t; cap *= 2;
            }
            struct xtcpcb *x = &rows[n++];
            struct in_sockinfo *in = &s.psi.soi_proto.pri_tcp.tcpsi_ini;
            memset(x, 0, sizeof(*x));
            x->xt_len = sizeof(*x);
            x->xt_inp.inp_vflag = in->insi_vflag;
            x->xt_inp.inp_lport = in->insi_lport;
            x->xt_inp.inp_fport = in->insi_fport;
            memcpy(&x->xt_inp.inp_dependladdr, &in->insi_laddr, 16);
            memcpy(&x->xt_inp.inp_dependfaddr, &in->insi_faddr, 16);
            x->xt_tp.t_state = s.psi.soi_proto.pri_tcp.tcpsi_state;
            x->xt_socket.xso_len = sizeof(x->xt_socket);
            x->xt_socket.xso_protocol = IPPROTO_TCP;
            x->xt_socket.xso_family = s.psi.soi_family;
            x->xt_socket.so_pcb = pcb;
        }
        free(f);
    }
    struct xinpgen h = { .xig_len = sizeof(h), .xig_count = (u_int)n, .xig_gen = 1 };
    *len = 2 * sizeof(h) + n * sizeof(*rows);
    char *out = rows ? malloc(*len) : NULL;
    if (out) {
        memcpy(out, &h, sizeof(h));
        memcpy(out + sizeof(h), rows, n * sizeof(*rows));
        memcpy(out + sizeof(h) + n * sizeof(*rows), &h, sizeof(h));
    }
    free(rows);
    return out;
}

int sysctl(int *mib, u_int cnt, void *old, size_t *oldlen, void *new, size_t newlen) {
    static int (*real)(int *, u_int, void *, size_t *, void *, size_t);
    if (cnt == 4 && mib[0] == CTL_NET && mib[1] == PF_INET && mib[2] == IPPROTO_TCP && mib[3] == TCPCTL_PCBLIST && oldlen) {
        size_t len;
        char *b = build(&len);
        if (!b) { errno = ENOMEM; return -1; }
        if (!old) *oldlen = len + 64 * sizeof(struct xtcpcb); /* slack: sockets may appear between calls */
        else if (*oldlen < len) { free(b); errno = ENOMEM; return -1; }
        else { memcpy(old, b, len); *oldlen = len; }
        free(b);
        return 0;
    }
    if (!real && !(real = symc("sysctl"))) { errno = ENOSYS; return -1; }
    return real(mib, cnt, old, oldlen, new, newlen);
}
