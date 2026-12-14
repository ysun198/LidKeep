# SPDX-FileCopyrightText: 2026 LidKeep contributors
# SPDX-License-Identifier: GPL-3.0-only

"""Atomic directory moves for the App and the release tools."""
import ctypes
import os


def install_directory(source, destination, *, replace=False):
    """On macOS, publish an entire directory in one filesystem operation."""
    # Darwin sys/stdio.h. A filesystem without the requested atomic operation
    # must fail before moving the current directory out of its public location.
    rename = ctypes.CDLL(None, use_errno=True).renamex_np
    rename.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint)
    rename.restype = ctypes.c_int
    swap, exclusive = 0x00000002, 0x00000004
    if rename(os.fsencode(source), os.fsencode(destination), swap if replace else exclusive):
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code), str(destination))
