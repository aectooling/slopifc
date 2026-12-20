"""Generic credentials for the current Windows user on this PC (WinCred)."""

import ctypes as ct
from ctypes import wintypes as wt


CRED_TYPE_GENERIC = 1
CRED_PERSIST_LOCAL_MACHINE = 2
ERROR_NOT_FOUND = 1168


class Credential(ct.Structure):
    # CREDENTIALW from wincred.h. The blob is length-delimited, not a C string.
    _fields_ = [
        ("Flags", wt.DWORD), ("Type", wt.DWORD), ("TargetName", wt.LPWSTR),
        ("Comment", wt.LPWSTR), ("LastWritten", wt.FILETIME),
        ("CredentialBlobSize", wt.DWORD), ("CredentialBlob", ct.c_void_p),
        ("Persist", wt.DWORD), ("AttributeCount", wt.DWORD),
        ("Attributes", ct.c_void_p), ("TargetAlias", wt.LPWSTR), ("UserName", wt.LPWSTR),
    ]


_api = ct.WinDLL("advapi32.dll", use_last_error=True)
_ptr = ct.POINTER(Credential)
_api.CredReadW.argtypes = [wt.LPCWSTR, wt.DWORD, wt.DWORD, ct.POINTER(_ptr)]
_api.CredReadW.restype = wt.BOOL
_api.CredWriteW.argtypes = [_ptr, wt.DWORD]
_api.CredWriteW.restype = wt.BOOL
_api.CredDeleteW.argtypes = [wt.LPCWSTR, wt.DWORD, wt.DWORD]
_api.CredDeleteW.restype = wt.BOOL
_api.CredFree.argtypes = [ct.c_void_p]
_api.CredFree.restype = None


def read(name):
    record = _ptr()
    if not _api.CredReadW(name, CRED_TYPE_GENERIC, 0, ct.byref(record)):
        error = ct.get_last_error()
        if error == ERROR_NOT_FOUND:
            return None
        raise ct.WinError(error)
    try:
        item = record.contents
        return ct.string_at(item.CredentialBlob, item.CredentialBlobSize).decode("utf-16-le")
    finally:
        _api.CredFree(record)


def save(name, value):
    data = value.encode("utf-16-le")
    blob = ct.create_string_buffer(data)
    record = Credential(Type=CRED_TYPE_GENERIC, TargetName=name, UserName="slopifc",
                        Persist=CRED_PERSIST_LOCAL_MACHINE, CredentialBlobSize=len(data),
                        CredentialBlob=ct.addressof(blob))
    try:
        if not _api.CredWriteW(ct.byref(record), 0):
            raise ct.WinError(ct.get_last_error())
    finally:
        ct.memset(blob, 0, ct.sizeof(blob))


def forget(name):
    if not _api.CredDeleteW(name, CRED_TYPE_GENERIC, 0):
        error = ct.get_last_error()
        if error != ERROR_NOT_FOUND:
            raise ct.WinError(error)
