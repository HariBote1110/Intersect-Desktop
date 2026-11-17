// Minimal UEFI chainloader used only to test the V3 VMM: the AAVMF build has no
// UEFI Shell, so this loads \EFI\BOOT\kernel.efi with the command line the
// design note asks the shell to pass, standing in for that shell command.
typedef unsigned char UINT8;
typedef unsigned short UINT16;
typedef unsigned int UINT32;
typedef unsigned long long UINT64;
typedef UINT64 UINTN;
typedef unsigned short CHAR16;
typedef void *EFI_HANDLE;
typedef UINT64 EFI_STATUS;

#define EFI_SUCCESS 0ull
#define EFI_OPEN_PROTOCOL_GET_PROTOCOL 0x02

typedef struct {
    UINT64 Signature;
    UINT32 Revision;
    UINT32 HeaderSize;
    UINT32 CRC32;
    UINT32 Reserved;
} TABLE_HEADER;

typedef struct {
    TABLE_HEADER Hdr;
    CHAR16 *FirmwareVendor;
    UINT32 FirmwareRevision;
    UINT32 Pad;
    EFI_HANDLE ConsoleInHandle;
    void *ConIn;
    EFI_HANDLE ConsoleOutHandle;
    void *ConOut;
    EFI_HANDLE StdErrHandle;
    void *StdErr;
    void *RuntimeServices;
    void *BootServices;
} SYSTEM_TABLE;

typedef struct {
    UINT32 Revision;
    EFI_HANDLE ParentHandle;
    SYSTEM_TABLE *SystemTable;
    EFI_HANDLE DeviceHandle;
    void *FilePath;
    void *Reserved;
    UINT32 LoadOptionsSize;
    void *LoadOptions;
    void *ImageBase;
    UINT64 ImageSize;
    UINT32 ImageCodeType;
    UINT32 ImageDataType;
    EFI_STATUS (*Unload)(EFI_HANDLE);
} LOADED_IMAGE;

typedef struct {
    UINT64 Revision;
    EFI_STATUS (*Open)(void *, void **, CHAR16 *, UINT64, UINT64);
    EFI_STATUS (*Close)(void *);
    EFI_STATUS (*Delete)(void *);
    EFI_STATUS (*Read)(void *, UINTN *, void *);
    EFI_STATUS (*Write)(void *, UINTN *, void *);
    EFI_STATUS (*GetPosition)(void *, UINT64 *);
    EFI_STATUS (*SetPosition)(void *, UINT64);
    EFI_STATUS (*GetInfo)(void *, void *, UINTN *, void *);
    EFI_STATUS (*SetInfo)(void *, void *, UINTN, void *);
    EFI_STATUS (*Flush)(void *);
} FILE_PROTOCOL;

typedef struct {
    UINT64 Revision;
    EFI_STATUS (*OpenVolume)(void *, FILE_PROTOCOL **);
} FILE_SYSTEM;

typedef struct {
    TABLE_HEADER Hdr;
    void *RaiseTPL;
    void *RestoreTPL;
    EFI_STATUS (*AllocatePages)(UINT32, UINT32, UINTN, UINT64 *);
    EFI_STATUS (*FreePages)(UINT64, UINTN);
    void *GetMemoryMap;
    EFI_STATUS (*AllocatePool)(UINT32, UINTN, void **);
    EFI_STATUS (*FreePool)(void *);
} BOOT_SERVICES_HEAD;

// The full table is only needed for the calls past FreePool; keep the layout
// explicit so the pointers line up with the specification.
typedef struct {
    TABLE_HEADER Hdr;
    void *RaiseTPL;
    void *RestoreTPL;
    void *AllocatePages;
    void *FreePages;
    void *GetMemoryMap;
    void *AllocatePool;
    void *FreePool;
    void *CreateEvent;
    void *SetTimer;
    void *WaitForEvent;
    void *SignalEvent;
    void *CloseEvent;
    void *CheckEvent;
    void *InstallProtocolInterface;
    void *ReinstallProtocolInterface;
    void *UninstallProtocolInterface;
    EFI_STATUS (*HandleProtocol)(EFI_HANDLE, void *, void **);
    void *Reserved;
    void *RegisterProtocolNotify;
    void *LocateHandle;
    void *LocateDevicePath;
    void *InstallConfigurationTable;
    EFI_STATUS (*LoadImage)(void *, EFI_HANDLE, void *, void *, UINTN, EFI_HANDLE *);
    EFI_STATUS (*StartImage)(EFI_HANDLE, UINTN *, CHAR16 **);
    void *Exit;
    void *UnloadImage;
    void *ExitBootServices;
    void *GetNextMonotonicCount;
    EFI_STATUS (*Stall)(UINTN);
    EFI_STATUS (*SetWatchdogTimer)(UINTN, UINT64, UINTN, CHAR16 *);
} BOOT_SERVICES;

typedef struct {
    void *Reset;
    EFI_STATUS (*OutputString)(void *, CHAR16 *);
} TEXT_OUTPUT;

static const UINT8 loadedImageGuid[16] = {
    0xa1, 0x31, 0x1b, 0x5b, 0x62, 0x95, 0xd2, 0x11,
    0x8e, 0x3f, 0x00, 0xa0, 0xc9, 0x69, 0x72, 0x3b,
};
static const UINT8 devicePathGuid[16] = {
    0x91, 0x6e, 0x57, 0x09, 0x3f, 0x6d, 0xd2, 0x11,
    0x8e, 0x39, 0x00, 0xa0, 0xc9, 0x69, 0x72, 0x3b,
};
static const UINT8 fileSystemGuid[16] = {
    0x22, 0x5b, 0x4e, 0x96, 0x59, 0x64, 0xd2, 0x11,
    0x8e, 0x39, 0x00, 0xa0, 0xc9, 0x69, 0x72, 0x3b,
};

static CHAR16 targetName[] = {
    '\\', 'E', 'F', 'I', '\\', 'B', 'O', 'O', 'T', '\\',
    'k', 'e', 'r', 'n', 'e', 'l', '.', 'e', 'f', 'i', 0,
};
static CHAR16 commandLine[] = {
    'i', 'n', 'i', 't', 'r', 'd', '=', '\\', 'i', 'n', 'i', 't', 'r', 'a',
    'm', 'f', 's', '-', 'v', 'i', 'r', 't', ' ',
    'e', 'a', 'r', 'l', 'y', 'c', 'o', 'n', '=', 'p', 'l', '0', '1', '1',
    ',', '0', 'x', '0', '9', '0', '0', '0', '0', '0', '0', ' ',
    'r', 'd', 'i', 'n', 'i', 't', '=', '/', 'b', 'i', 'n', '/', 's', 'h', 0,
};

static void printStatus(TEXT_OUTPUT *out, const char *label, EFI_STATUS status) {
    static const char digits[] = "0123456789abcdef";
    CHAR16 buffer[80];
    int index = 0;
    while (label[index] != 0 && index < 40) { buffer[index] = (CHAR16)label[index]; index += 1; }
    buffer[index++] = ' ';
    buffer[index++] = '0';
    buffer[index++] = 'x';
    for (int shift = 60; shift >= 0; shift -= 4) {
        buffer[index++] = (CHAR16)digits[(status >> shift) & 0xf];
    }
    buffer[index++] = '\r';
    buffer[index++] = '\n';
    buffer[index] = 0;
    out->OutputString(out, buffer);
}

static void print(TEXT_OUTPUT *out, const char *text) {
    CHAR16 buffer[200];
    int index = 0;
    while (text[index] != 0 && index < 199) {
        buffer[index] = (CHAR16)text[index];
        index += 1;
    }
    buffer[index] = 0;
    out->OutputString(out, buffer);
}

EFI_STATUS efi_main(EFI_HANDLE image, SYSTEM_TABLE *systemTable) {
    BOOT_SERVICES *bs = (BOOT_SERVICES *)systemTable->BootServices;
    BOOT_SERVICES_HEAD *head = (BOOT_SERVICES_HEAD *)systemTable->BootServices;
    TEXT_OUTPUT *out = (TEXT_OUTPUT *)systemTable->ConOut;
    bs->SetWatchdogTimer(0, 0, 0, 0);

    LOADED_IMAGE *self = 0;
    EFI_STATUS status = bs->HandleProtocol(image, (void *)loadedImageGuid, (void **)&self);
    if (status != EFI_SUCCESS) {
        print(out, "chain: no loaded image protocol\r\n");
        return status;
    }

    FILE_SYSTEM *fs = 0;
    status = bs->HandleProtocol(self->DeviceHandle, (void *)fileSystemGuid, (void **)&fs);
    if (status != EFI_SUCCESS) {
        print(out, "chain: no file system on the image device\r\n");
        return status;
    }
    FILE_PROTOCOL *root = 0;
    status = fs->OpenVolume(fs, &root);
    if (status != EFI_SUCCESS) {
        print(out, "chain: open volume failed\r\n");
        return status;
    }
    FILE_PROTOCOL *file = 0;
    status = root->Open(root, (void **)&file, targetName, 0x1 /* read */, 0);
    if (status != EFI_SUCCESS) {
        print(out, "chain: \\EFI\\BOOT\\kernel.efi not found\r\n");
        return status;
    }

    // Read the whole image into pool memory; LoadImage takes it from there and
    // keeps our own device path, so `initrd=` resolves on the same volume.
    void *buffer = 0;
    UINTN size = 16 * 1024 * 1024;
    status = head->AllocatePool(2 /* EfiLoaderData */, size, &buffer);
    if (status != EFI_SUCCESS) {
        print(out, "chain: allocate pool failed\r\n");
        return status;
    }
    UINTN readSize = size;
    status = file->Read(file, &readSize, buffer);
    if (status != EFI_SUCCESS) {
        print(out, "chain: read failed\r\n");
        return status;
    }

    // The child needs a device path on the same volume so that the kernel's
    // `initrd=` option resolves; take the volume path and append our file node.
    static UINT8 path[1024];
    UINT8 *volume = 0;
    status = bs->HandleProtocol(self->DeviceHandle, (void *)devicePathGuid, (void **)&volume);
    if (status != EFI_SUCCESS) {
        print(out, "chain: no device path on the volume\r\n");
        return status;
    }
    UINTN used = 0;
    while (1) {
        UINT8 type = volume[0];
        UINT16 length = (UINT16)(volume[2] | (volume[3] << 8));
        if (type == 0x7f) { break; }
        for (UINTN i = 0; i < length; i += 1) { path[used + i] = volume[i]; }
        used += length;
        volume += length;
    }
    path[used + 0] = 4;
    path[used + 1] = 4;
    UINTN nameBytes = 0;
    while (targetName[nameBytes / 2] != 0) { nameBytes += 2; }
    UINT16 nodeLength = (UINT16)(4 + nameBytes + 2);
    path[used + 2] = (UINT8)nodeLength;
    path[used + 3] = (UINT8)(nodeLength >> 8);
    for (UINTN i = 0; i < nameBytes; i += 2) {
        path[used + 4 + i] = (UINT8)targetName[i / 2];
        path[used + 5 + i] = (UINT8)(targetName[i / 2] >> 8);
    }
    used += nodeLength;
    path[used + 0] = 0x7f; path[used + 1] = 0xff;
    path[used + 2] = 4;    path[used + 3] = 0;
    used += 4;

    EFI_HANDLE child = 0;
    status = bs->LoadImage(0, image, path, buffer, readSize, &child);
    if (status != EFI_SUCCESS) {
        printStatus(out, "chain: LoadImage failed", status);
        return status;
    }

    LOADED_IMAGE *childImage = 0;
    status = bs->HandleProtocol(child, (void *)loadedImageGuid, (void **)&childImage);
    if (status == EFI_SUCCESS) {
        UINTN optionsSize = 0;
        while (commandLine[optionsSize / 2] != 0) { optionsSize += 2; }
        optionsSize += 2;
        childImage->LoadOptions = commandLine;
        childImage->LoadOptionsSize = (UINT32)optionsSize;
    }
    print(out, "chain: starting the kernel with the initramfs\r\n");

    UINTN exitSize = 0;
    CHAR16 *exitData = 0;
    status = bs->StartImage(child, &exitSize, &exitData);
    print(out, "chain: the loaded image returned\r\n");
    return status;
}
