; Use the Windows SHA-256 provider. The empty result means unavailable,
; unreadable, a directory or a reparse point. Such files must be kept.
Var HashPath
Var Digest

!macro FileDigest prefix
Function ${prefix}FileDigest
    System::Store "s"
    StrCpy $0 $HashPath
    StrCpy $Digest ""
    System::Call 'kernel32::GetFileAttributesW(w r0) i.r1'
    IntOp $1 $1 & 0x410
    StrCmp $1 0 0 done
    System::Call 'kernel32::CreateFileW(w r0, i 0x80000000, i 1, p 0, i 3, i 0x08200000, p 0) p.r1'
    StrCmp $1 -1 done
    System::Call 'advapi32::CryptAcquireContextW(*p .r2, p 0, p 0, i 24, i 0xf0000000) i.r9'
    StrCmp $9 0 close
    System::Call 'advapi32::CryptCreateHash(p r2, i 0x800c, p 0, i 0, *p .r3) i.r9'
    StrCmp $9 0 release
    System::Alloc 65536
    Pop $4
    StrCmp $4 0 destroy
read:
    System::Call 'kernel32::ReadFile(p r1, p r4, i 65536, *i .r5, p 0) i.r9'
    StrCmp $9 0 free
    StrCmp $5 0 finish
    System::Call 'advapi32::CryptHashData(p r3, p r4, i r5, i 0) i.r9'
    StrCmp $9 0 free read
finish:
    System::Call 'advapi32::CryptGetHashParam(p r3, i 2, p r4, *i 32, i 0) i.r9'
    StrCmp $9 0 free
    System::Call 'crypt32::CryptBinaryToStringW(p r4, i 32, i 0x4000000c, w .r0, *i 65) i.r9'
    StrCmp $9 0 free
    StrCpy $Digest $0
free:
    System::Free $4
destroy:
    System::Call 'advapi32::CryptDestroyHash(p r3)'
release:
    System::Call 'advapi32::CryptReleaseContext(p r2, i 0)'
close:
    System::Call 'kernel32::CloseHandle(p r1)'
done:
    System::Store "l"
FunctionEnd
!macroend
