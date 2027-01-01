// SPDX-License-Identifier: GPL-3.0-or-later
/*
 * u60-kmsgd.c - Unbuffered /dev/kmsg flight recorder for U60 Pro (MU5250)
 *
 * Streams /dev/kmsg records directly to persistent storage with O_APPEND
 * (handling Stage-1 in-place truncation rotations seamlessly) and triggers
 * immediate fdatasync() on KERN_WARNING..KERN_EMERG (level <= 4) or critical
 * subsystem transitions (ath12k, u60_wdi3, remoteproc, Oops/BUG/panic) while
 * avoiding flash wear on routine info/debug messages.
 */

#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static bool should_sync_record(const char *buf, size_t len)
{
    char *endp = NULL;
    unsigned long fac_prio = strtoul(buf, &endp, 10);

    if (endp && endp > buf && *endp == ',') {
        if ((fac_prio & 7UL) <= 4UL)
            return true;
    }

    (void)len;
    if (strstr(buf, "u60_wdi3:") || strstr(buf, "ath12k") ||
        strstr(buf, "remoteproc") || strstr(buf, "qcom_q6v5") ||
        strstr(buf, "Oops") || strstr(buf, "BUG:") ||
        strstr(buf, "Kernel panic") || strstr(buf, "Call trace"))
        return true;

    return false;
}

static void write_all(int fd, const char *buf, size_t len)
{
    size_t off = 0;

    while (off < len) {
        ssize_t wr = write(fd, buf + off, len - off);
        if (wr < 0) {
            if (errno == EINTR)
                continue;
            break;
        }
        off += (size_t)wr;
    }
}

int main(int argc, char **argv)
{
    const char *out_path = (argc > 1 && argv[1][0])
                               ? argv[1]
                               : "/data/openwrt-custom/state/ml-kmsg.log";
    char buf[8192];
    int kfd, lfd;

    signal(SIGPIPE, SIG_IGN);
    signal(SIGHUP, SIG_IGN);

    kfd = open("/dev/kmsg", O_RDONLY | O_CLOEXEC);
    if (kfd < 0)
        return 1;
    (void)lseek(kfd, 0, SEEK_SET);

    lfd = open(out_path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
    if (lfd < 0) {
        close(kfd);
        return 1;
    }

    for (;;) {
        ssize_t n = read(kfd, buf, sizeof(buf) - 1);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            if (errno == EPIPE) {
                /* Ring buffer wrapped while idle; continue from oldest valid record */
                continue;
            }
            if (errno == EAGAIN) {
                usleep(50000);
                continue;
            }
            break;
        }
        if (n == 0) {
            usleep(100000);
            continue;
        }
        buf[n] = '\0';
        write_all(lfd, buf, (size_t)n);
        if (should_sync_record(buf, (size_t)n))
            (void)fdatasync(lfd);
    }

    (void)fdatasync(lfd);
    close(lfd);
    close(kfd);
    return 0;
}
