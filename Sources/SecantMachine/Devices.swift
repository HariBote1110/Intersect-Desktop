import Hypervisor
import SecantCore

/// Everything the exception handlers need to reach.
package struct Devices: @unchecked Sendable {
    package let pl011: PL011
    package let pci: PCIHostBridge
    package let blockBackend: VirtioBlockBackend?
    package let diskDescriptor: Int32
    package let flash: CFIFlash?
    package let variableStore: VariableStore?
    package let rtc: PL031?
    package let fwCfg: FwCfg?
    package let memory: GuestMemory
    package let firmwareMode: Bool
    /// V4d. Kept here so the controller and the input devices outlive the
    /// start-up scope; the USB devices are created and attached before the
    /// vCPUs start and are only touched afterwards from the input thread.
    package let usbController: XHCIController?
    package let usbKeyboard: USBKeyboard?
    package let usbTablet: USBTablet?
    /// V4e. The models that only a warm reset has to reach: the handlers do not
    /// look at them, but the reset walks every device the guest can see.
    package let ramFB: RamFB?
    package let virtioPCI: VirtioPCIDevice?
    package let nvme: NVMeController?
    /// V4f. The virtio-gpu transport, so that a warm reset can return it to
    /// deviceStatus 0 (the backend is reset with it).
    package let virtioGPUPCI: VirtioPCIDevice?
    /// V4f. The virtio console transport that carries the clipboard.
    package let virtioConsolePCI: VirtioPCIDevice?
    /// `--share`. The virtio-fs transport, returned to deviceStatus 0 by a warm reset.
    package let virtioFSPCI: VirtioPCIDevice?
    /// `--gpu-boot-framebuffer`. Its configuration is forgotten by a warm reset.
    package let bootFramebuffer: BootFramebuffer?
    /// The power button's event device, present only with ACPI.
    package let genericEventDevice: GenericEventDevice?
    /// `--tpm-state`: the CRB device the guest's TPM accesses go to, nil without a TPM.
    package let tpm: TPMCRBDevice?
    /// `--audio`: the Intel HDA controller on PCI slot 7, nil without audio.
    package let hda: IntelHDAController?

    /// The memberwise initialiser, spelled out so that the CLI (a separate module) can build it.
    package init(pl011: PL011, pci: PCIHostBridge, blockBackend: VirtioBlockBackend?,
                 diskDescriptor: Int32, flash: CFIFlash?, variableStore: VariableStore?,
                 rtc: PL031?, fwCfg: FwCfg?, memory: GuestMemory, firmwareMode: Bool,
                 usbController: XHCIController?, usbKeyboard: USBKeyboard?, usbTablet: USBTablet?,
                 ramFB: RamFB?, virtioPCI: VirtioPCIDevice?, nvme: NVMeController?,
                 virtioGPUPCI: VirtioPCIDevice?, virtioConsolePCI: VirtioPCIDevice?,
                 virtioFSPCI: VirtioPCIDevice?, bootFramebuffer: BootFramebuffer?,
                 genericEventDevice: GenericEventDevice? = nil, tpm: TPMCRBDevice? = nil,
                 hda: IntelHDAController? = nil) {
        self.pl011 = pl011
        self.pci = pci
        self.blockBackend = blockBackend
        self.diskDescriptor = diskDescriptor
        self.flash = flash
        self.variableStore = variableStore
        self.rtc = rtc
        self.fwCfg = fwCfg
        self.memory = memory
        self.firmwareMode = firmwareMode
        self.usbController = usbController
        self.usbKeyboard = usbKeyboard
        self.usbTablet = usbTablet
        self.ramFB = ramFB
        self.virtioPCI = virtioPCI
        self.nvme = nvme
        self.virtioGPUPCI = virtioGPUPCI
        self.virtioConsolePCI = virtioConsolePCI
        self.virtioFSPCI = virtioFSPCI
        self.bootFramebuffer = bootFramebuffer
        self.genericEventDevice = genericEventDevice
        self.tpm = tpm
        self.hda = hda
    }
}
