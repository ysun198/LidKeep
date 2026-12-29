// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only
// Only for the disposable Sparkle fixture. Block before the first installer
// message, then let the same signed fixture retry with the real installer.
#include <fcntl.h>
#include <unistd.h>

int main(int argc, char **argv) {
    (void)argc;
    if (access(STALL, F_OK) != 0) {
        execv(INSTALLER, argv);
        return 1;
    }

    int flag = open(WAITING, O_WRONLY | O_CREAT | O_EXCL, 0600);
    if (flag < 0) return 1;
    close(flag);
    // Bound the lifetime if the test runner disappears.
    for (int i = 0; i < 300 && access(STALL, F_OK) == 0; ++i) usleep(100000);
    unlink(WAITING);
    return 0;
}
