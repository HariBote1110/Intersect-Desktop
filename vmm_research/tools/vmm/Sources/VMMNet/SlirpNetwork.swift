// VMMNet: the host side of the guest's network. SlirpNetwork will wrap
// libslirp (user-space NAT) on one dedicated thread and exchange Ethernet
// frames with a device model such as USBNCMDevice.
//
// This file is a placeholder so the target compiles while the tests are
// written first (TDD red); the implementation follows in the green step.