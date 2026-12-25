# UMI Address Remap

## Functionality
This module remaps UMI transactions across different memory regions. It assumes an address map in which each device owns a region of 2^IDSB bytes: with the default parameters (IDSB=40, IDW=16, AW=64), address bits [39:0] address locations within a device, bits [55:40] are the device ID used to route transactions to it, and bits [63:56] are reserved.

The module performs 2 functions. It allows remapping UMI transactions going to a UMI device to be redirected to a different device and it allows addresses within a certain range to be offsetted by a base address.

In order to accomplish the remapping, it accepts NMAPS input mappings from one device address to another. In the mapping, the bits being remapped are denoted by old_row_col_address and the bits being mapped to are denoted by new_row_col_address. The ID bits of dstaddr of an incoming transaction on the input UMI port are compared to the NMAPS different old_row_col_address and if a match is found, bits [55:40] of the dstaddr are replaced by the corresponding new_row_col_address.

The offset is accomplished by comparing the dstaddr of an incoming UMI packet to a lower and upper bound. If the dstaddr lies within the bounds (inclusive), then an offset is added to the dstaddr of the incoming UMI packet before it is sent out. Currently, only a single offset is permitted.

The offset mechanism gets priority over remapping. So if an incoming UMI packet contains a dstaddr that can be both offsetted and remapped, only the offsetted address will be sent out.

## Limitations
Any transactions to local devices (the device issuing the transaction) that use the current devices chipid in bits [55:40] are maintained as is even if a mapping exists. There exist two ways for a device to access its own local memory region, bits [55:40] can be set to the devices own chipid or they can be set to 0. To be clear, transactions to local memory regions that set bits [55:40] to 0 can still be remapped. Only local transactions that use chipid in bits [55:40] cannot be remapped. This allows the host to maintain access to critical local infrastructure including the memory that contains the various address mappings.

## For software developers
The primary intention of the remap feature is to allow a host to access main memory that exists in a different device's region. Current software for RISCV hosts tends to boot from address such as 0x8000_0000. The software would need to be rewritten in order to work with an address map where that memory sits in another device's region. This module allows a developer to remap and offset an outgoing transaction and thus boot from a device that might not be a part of the local memory region. After boot is complete, it is expected that the developer will reverse the remapping.
