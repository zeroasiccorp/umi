/******************************************************************************
 * Copyright 2020 Zero ASIC Corporation
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 *
 * ----
 *
 * Documentation:
 *
 * - The module translates a UMI request into a simple register interface
 *   of DW-bit registers at DW/8-byte aligned addresses.
 *
 * - Supported: REQ_READ, REQ_WRITE and REQ_POSTED of one register,
 *   2^SIZE = DW/8, LEN = 0, at an address aligned to DW/8. Each is one
 *   register cycle in the accept cycle. reg_wdata is udev_req_data and
 *   the response data is reg_rdata. On a wider bus the interconnect
 *   narrows the request and zero extends the response (UMI data is LSB
 *   aligned).
 *
 * - reg_addr is the byte address of the register (low bits zero). Read
 *   data must return in the same cycle as reg_read (no pipeline). A
 *   request is held until reg_ready is high.
 *
 * - Errors: any other read or write (SIZE, LEN or alignment) gets DEVERR.
 *   It is not blocked: it still makes its register cycle, a full register
 *   at reg_addr, so the register may be updated. A REQ_POSTED of that
 *   kind is written the same way, without a response. Every REQ_ATOMIC
 *   gets DEVERR with no register cycle. reg_err[1] in the register cycle
 *   is returned as the error. A response with ERR = DEVERR
 *   carries no data (0). All other request opcodes are dropped without a
 *   response.
 *
 * - Exclusive access is not supported and EX is ignored (README 3.3.8):
 *   an exclusive read or write is executed as a normal one and answered
 *   OK.
 *
 * - Address decode is the fabric's: every request that reaches the
 *   module is executed on the low RAW address bits.
 *
 * - One request per cycle: a new request is accepted in the cycle the
 *   previous response is taken. udev_req_ready depends combinationally on
 *   udev_resp_ready (as in umi_endpoint); the integrator must not make
 *   udev_resp_ready depend combinationally on udev_req_ready (insert a
 *   umi_buffer stage if a fabric would).
 *
 * - Parameters: DW, the register width, is a power of two, DW >= 16.
 *   CW = 32.
 *
 *****************************************************************************/

module umi_regif
  #(parameter RAW = 32,       // register address width (RAW<=AW)
    // umi standard parameters
    parameter CW = 32,        // command width
    parameter AW = 64,        // address width
    parameter DW = 32         // data and register width
    )
   (// clk, reset
    input               clk,       //clk
    input               nreset,    //async active low reset
    // UMI transaction
    input               udev_req_valid,
    input [CW-1:0]      udev_req_cmd,
    input [AW-1:0]      udev_req_dstaddr,
    input [AW-1:0]      udev_req_srcaddr,
    input [DW-1:0]      udev_req_data,
    output              udev_req_ready,
    output reg          udev_resp_valid,
    output [CW-1:0]     udev_resp_cmd,
    output reg [AW-1:0] udev_resp_dstaddr,
    output reg [AW-1:0] udev_resp_srcaddr,
    output [DW-1:0]     udev_resp_data,
    input               udev_resp_ready,
    // single-port register interface
    output              reg_write, // write enable
    output              reg_read,  // read request
    output [RAW-1:0]    reg_addr,  // register byte address
    output [DW-1:0]     reg_wdata, // write data
    output [1:0]        reg_prot,  // protection
    input [DW-1:0]      reg_rdata, // read data
    input [1:0]         reg_err,   // device error
    input               reg_ready  // device is ready
    );

`include "umi_messages.vh"

   localparam RAL = $clog2(DW / 8);      // register byte offset bits

   localparam [2:0] RSZ = RAL[2:0];      // SIZE of a register access

   // local state
   reg [CW-1:27]     hdr_hi;             // request command, hostid
   reg [24:5]        hdr_lo;             // request command, size to ex
   reg [4:0]         rop_r;              // response opcode
   reg [1:0]         err_r;              // response error
   reg [DW-1:0]      rdata_r;            // response data

   // local wires
   wire [4:0]        req_opcode;
   wire [2:0]        req_size;
   wire [7:0]        req_len;
   wire              cmd_read;
   wire              cmd_write;
   wire              cmd_posted;
   wire              cmd_atomic;
   wire              legal;
   wire              beat;
   wire              respond;
   wire [1:0]        err_req;
   wire [1:0]        err_cur;

   //######################################
   // UMI Request
   //######################################

   assign req_opcode = udev_req_cmd[UMI_OPCODE_MSB:UMI_OPCODE_LSB];
   assign req_size   = udev_req_cmd[UMI_SIZE_MSB:UMI_SIZE_LSB];
   assign req_len    = udev_req_cmd[UMI_LEN_MSB:UMI_LEN_LSB];

   assign cmd_read   = (req_opcode == UMI_REQ_READ);
   assign cmd_write  = (req_opcode == UMI_REQ_WRITE);
   assign cmd_posted = (req_opcode == UMI_REQ_POSTED);
   assign cmd_atomic = (req_opcode == UMI_REQ_ATOMIC);

   // one register, aligned
   assign legal   = (req_size == RSZ) & (req_len == 8'h00) &
                    ~|udev_req_dstaddr[RAL-1:0];

   assign respond = cmd_read | cmd_write | cmd_atomic;

   // an unsupported request is flagged in the response (not blocked)
   assign err_req = (cmd_atomic | ~legal) ? 2'b10 : // DEVERR
                                            2'b00;

   // a new request while the previous response is being taken
   assign udev_req_ready = reg_ready &
                           (udev_resp_ready | ~udev_resp_valid);

   // request accepted
   assign beat = udev_req_valid & udev_req_ready;

   //######################################
   // Register Interface
   //######################################

   assign reg_write = beat & (cmd_write | cmd_posted);
   assign reg_read  = beat & cmd_read;
   assign reg_addr  = {udev_req_dstaddr[RAW-1:RAL], {RAL{1'b0}}};
   assign reg_wdata = udev_req_data;
   assign reg_prot  = udev_req_cmd[UMI_PROT_MSB:UMI_PROT_LSB];

   //######################################
   // UMI Response
   //######################################

   // the request error wins over the device error
   assign err_cur = err_req[1]                            ? err_req :
                    ((reg_read | reg_write) & reg_err[1]) ? reg_err :
                                                            2'b00;

   //1. Set when an answered request is accepted
   //2. If no new response and output is ready, clear
   always @(posedge clk or negedge nreset)
     if (!nreset)
       udev_resp_valid <= 1'b0;
     else if (beat & respond)
       udev_resp_valid <= 1'b1;
     else if (udev_resp_ready)
       udev_resp_valid <= 1'b0;

   always @ (posedge clk)
     if (beat)
       begin
          hdr_hi            <= udev_req_cmd[CW-1:UMI_USER_MSB+1];
          hdr_lo            <= udev_req_cmd[UMI_USER_LSB-1:UMI_OPCODE_MSB+1];
          rop_r             <= cmd_write ? UMI_RESP_WRITE : UMI_RESP_READ;
          err_r             <= err_cur;
          rdata_r           <= (cmd_read & ~err_cur[1]) ? reg_rdata :
                                                          {DW{1'b0}};
          udev_resp_dstaddr <= udev_req_srcaddr;
          udev_resp_srcaddr <= udev_req_dstaddr;
       end

   // all fields but opcode and error are those of the request
   assign udev_resp_cmd = {hdr_hi, err_r, hdr_lo, rop_r};

   assign udev_resp_data = rdata_r;

endmodule
