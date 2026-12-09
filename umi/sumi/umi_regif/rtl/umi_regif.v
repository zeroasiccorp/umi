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
 *   of RW-bit registers at RW/8-byte aligned addresses.
 *
 * - Executed: REQ_READ, REQ_WRITE and REQ_POSTED of (LEN+1)*2^SIZE bytes,
 *   at most DW/8, at an address aligned to 2^SIZE. The access is split into
 *   one register cycle per RW/8-byte register it touches, lowest address
 *   first: a 32-bit access with RW=32 is one cycle, a 64-bit access two.
 *
 * - UMI data is LSB aligned. Write data moves to the byte lanes of the
 *   address and reg_wstrb marks the bytes written; read data moves down to
 *   bit 0 and bytes outside the access read 0. reg_wstrb is also valid
 *   during a read, for registers with read side effects.
 *
 * - reg_addr is the byte address of the register (low bits zero). Read
 *   data must return in the same cycle as reg_read (no pipeline). A cycle
 *   is held until reg_ready is high.
 *
 * - Errors: a REQ_READ or REQ_WRITE that cannot be executed (size, length
 *   or alignment) and every REQ_ATOMIC get DEVERR with no register cycle.
 *   reg_err[1] set in any register cycle of an access is returned as that
 *   access's error (the first one wins). A response with ERR = DEVERR or
 *   NETERR carries no data (0). A REQ_POSTED that cannot be executed and
 *   all other request opcodes are dropped without a response.
 *
 * - Exclusive access is not supported: an exclusive read is executed and
 *   answered OK, an exclusive write is not executed and answered OK
 *   (README 3.3.8). Exclusive requests with LEN != 0 get DEVERR.
 *
 * - Address check: with GRPAW != 0 the address bits [GRPOFFSET+:GRPAW]
 *   must equal GRPID. A request outside the group is not executed; a read,
 *   write or atomic is answered NETERR. Set GRPAW = 0 to disable the check.
 *
 * - One request at a time. With SAFE=1, udev_req_ready has no
 *   combinational path from udev_resp_ready, and a request that is
 *   answered is followed by one idle cycle. With SAFE=0 a new request is
 *   accepted in the cycle the response is taken. Posted writes run at one
 *   per register cycle in both modes.
 *
 * - Parameters: RW is a power of two, 16 <= RW <= DW. CW = 32.
 *
 * Demo:
 *
 * >> iverilog umi_regif.v -DTB_UMI_REGIF -y . -I.
 * >> ./a.out
 *
 *****************************************************************************/

module umi_regif
  #(parameter RW = 32,        // register data width (RW<=DW)
    parameter RAW = 32,       // register address width (RAW<=AW)
    parameter GRPOFFSET = 24, // group address offset
    parameter GRPAW = 0,      // group address width
    parameter GRPID = 0,      // group ID
    parameter SAFE = 1,       // 1: no combinatorial path, low performance
    // umi standard parameters
    parameter CW = 32,        // command width
    parameter AW = 64,        // address width
    parameter DW = 64         // data width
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
    output [RW-1:0]     reg_wdata, // write data in its byte lanes
    output [RW/8-1:0]   reg_wstrb, // byte strobes
    output [1:0]        reg_prot,  // protection
    input [RW-1:0]      reg_rdata, // read data
    input [1:0]         reg_err,   // device error
    input               reg_ready  // device is ready
    );

`include "umi_messages.vh"

   localparam RB  = RW / 8;              // bytes per register
   localparam RAL = $clog2(RB);          // register byte offset bits
   localparam NB  = DW / 8;              // bytes per umi word
   localparam XW  = DW + RW;             // data aligned to byte lanes
   localparam XB  = XW / 8;
   localparam SHW = $clog2(XW) + 1;      // read placement shift width

   localparam [RAW-1:0]  RBA  = RB[RAW-1:0];
   localparam [SHW-1:0]  DWS  = DW[SHW-1:0];
   localparam [SHW-1:0]  RWS  = RW[SHW-1:0];

   // local state
   reg               busy;               // more register cycles to go
   reg               wr_r;               // access is a write
   reg               rsp_r;              // access is answered
   reg [RAW-1:0]     addr_r;             // next register address
   reg [DW-1:0]      wbuf;               // remaining write data
   reg [NB-1:0]      sbuf;               // remaining byte strobes
   reg [SHW-1:0]     rsh_r;              // read placement of next cycle
   reg [CW-1:27]     hdr_hi;             // request command, hostid
   reg [24:5]        hdr_lo;             // request command, size to ex
   reg [4:0]         rop_r;              // response opcode
   reg [1:0]         err_r;              // response error
   reg [DW-1:0]      acc;                // read data

   // local wires
   wire [4:0]        req_opcode;
   wire [2:0]        req_size;
   wire [7:0]        req_len;
   wire              req_ex;
   wire              cmd_read;
   wire              cmd_write;
   wire              cmd_posted;
   wire              cmd_atomic;
   wire              match;
   wire              beat;
   wire [15:0]       nbytes;
   wire              fits;
   wire              aligned;
   wire              shape;
   wire              do_read;
   wire              do_write;
   wire              access;
   wire              respond;
   wire [1:0]        err_req;
   wire [RAL-1:0]    offset;
   wire [NB-1:0]     lmask;
   wire [XB-1:0]     bmask;
   wire [XW-1:0]     xdata;
   wire              cur_write;
   wire              cur_resp;
   wire [RB-1:0]     cur_strb;
   wire [NB-1:0]     cur_rest_s;
   wire [DW-1:0]     cur_rest_w;
   wire [SHW-1:0]    cur_rsh;
   wire              go;
   wire              last;
   wire              finish;
   wire [RW-1:0]     rmask;
   wire [XW-1:0]     rplace;
   wire [1:0]        err_cur;

   genvar            i;

   //######################################
   // UMI Request
   //######################################

   generate
     if (GRPAW != 0)
       begin : g_match
          assign match = (udev_req_dstaddr[GRPOFFSET+:GRPAW] ==
                          GRPID[GRPAW-1:0]);
       end
     else
       begin : g_nomatch
          assign match = 1'b1;
       end
   endgenerate

   assign req_opcode = udev_req_cmd[UMI_OPCODE_MSB:UMI_OPCODE_LSB];
   assign req_size   = udev_req_cmd[UMI_SIZE_MSB:UMI_SIZE_LSB];
   assign req_len    = udev_req_cmd[UMI_LEN_MSB:UMI_LEN_LSB];
   assign req_ex     = udev_req_cmd[UMI_EX_BIT];

   assign cmd_read   = (req_opcode == UMI_REQ_READ);
   assign cmd_write  = (req_opcode == UMI_REQ_WRITE);
   assign cmd_posted = (req_opcode == UMI_REQ_POSTED);
   assign cmd_atomic = (req_opcode == UMI_REQ_ATOMIC);

   // bytes in the access, (LEN+1)*2^SIZE
   assign nbytes  = ({8'h00, req_len} + 16'd1) << req_size;
   assign fits    = ({16'h0000, nbytes} <= NB);
   assign aligned = ((udev_req_dstaddr[6:0] & ~(7'h7F << req_size)) == 7'h00);
   assign shape   = fits & aligned & (~req_ex | (req_len == 8'h00));

   assign do_read  = cmd_read & match & shape;
   assign do_write = ((cmd_write & ~req_ex) | cmd_posted) & match & shape;
   assign access   = do_read | do_write;
   assign respond  = cmd_read | cmd_write | cmd_atomic;

   assign err_req = ~respond                       ? 2'b00 :
                    ~match                         ? 2'b11 : // NETERR
                    (cmd_atomic | ~shape)          ? 2'b10 : // DEVERR
                                                     2'b00;

   // The unsafe combinatorial path from resp_ready-->req_ready has the
   // potential of causing combinatorial loops in designs that connect
   // ready signals together
   generate
     if (SAFE)
       begin : g_safe
          assign udev_req_ready = reg_ready & ~busy & ~udev_resp_valid;
       end
     else
       begin : g_fast
          assign udev_req_ready = reg_ready & ~busy &
                                  (udev_resp_ready | ~udev_resp_valid);
       end
   endgenerate

   // request accepted
   assign beat = udev_req_valid & udev_req_ready;

   //######################################
   // Register Interface
   //######################################

   // byte strobes and write data of the access in its byte lanes, from
   // the first register on
   assign offset = udev_req_dstaddr[RAL-1:0];
   assign lmask  = ~({NB{1'b1}} << nbytes);
   assign bmask  = {{RB{1'b0}}, lmask} << offset;
   assign xdata  = {{RW{1'b0}}, udev_req_data} << {offset, 3'b000};

   // the first register cycle is the accept cycle, the rest follow
   assign cur_write  = busy ? wr_r : do_write;
   assign cur_resp   = busy ? rsp_r : respond;
   assign cur_strb   = busy ? sbuf[RB-1:0] : bmask[RB-1:0];
   assign cur_rest_s = busy ? (sbuf >> RB) : bmask[XB-1:RB];
   assign cur_rest_w = busy ? (wbuf >> RW) : xdata[XW-1:RW];
   assign cur_rsh    = busy ? rsh_r : (DWS + {{(SHW-RAL-3){1'b0}}, offset, 3'b000});

   assign go     = (beat & access) | (busy & reg_ready);
   assign last   = ~|cur_rest_s;

   assign reg_write = go & cur_write;
   assign reg_read  = go & ~cur_write;
   assign reg_addr  = busy ? addr_r :
                      {udev_req_dstaddr[RAW-1:RAL], {RAL{1'b0}}};
   assign reg_wdata = busy ? wbuf[RW-1:0] : xdata[RW-1:0];
   assign reg_wstrb = cur_strb;
   assign reg_prot  = busy ? hdr_lo[UMI_PROT_MSB:UMI_PROT_LSB] :
                      udev_req_cmd[UMI_PROT_MSB:UMI_PROT_LSB];

   always @ (posedge clk or negedge nreset)
     if (!nreset)
       busy <= 1'b0;
     else if (go)
       busy <= ~last;

   always @ (posedge clk)
     begin
        if (beat)
          begin
             wr_r  <= do_write;
             rsp_r <= respond;
          end
        if (go)
          begin
             addr_r <= reg_addr + RBA;
             wbuf   <= cur_rest_w;
             sbuf   <= cur_rest_s;
             rsh_r  <= cur_rsh - RWS;
          end
     end

   //######################################
   // UMI Response
   //######################################

   // read data bytes of this cycle, placed at their offset in the response
   generate
     for (i = 0; i < RB; i = i + 1)
       begin : g_rmask
          assign rmask[8*i+:8] = {8{cur_strb[i]}};
       end
   endgenerate

   assign rplace = {reg_rdata & rmask, {DW{1'b0}}} >> cur_rsh;

   // first device error of the access wins
   assign err_cur = beat ? err_req : err_r;

   assign finish = (beat & respond & ~access) | (go & last & cur_resp);

   //1. Set when the last register cycle of an answered request is done,
   //   or when an answered request is accepted without one
   //2. If no new response and output is ready, clear
   always @(posedge clk or negedge nreset)
     if (!nreset)
       udev_resp_valid <= 1'b0;
     else if (finish)
       udev_resp_valid <= 1'b1;
     else if (udev_resp_ready)
       udev_resp_valid <= 1'b0;

   always @ (posedge clk)
     begin
        if (beat)
          begin
             hdr_hi            <= udev_req_cmd[CW-1:UMI_USER_MSB+1];
             hdr_lo            <= udev_req_cmd[UMI_USER_LSB-1:UMI_OPCODE_MSB+1];
             rop_r             <= cmd_write ? UMI_RESP_WRITE : UMI_RESP_READ;
             udev_resp_dstaddr <= udev_req_srcaddr;
             udev_resp_srcaddr <= udev_req_dstaddr;
          end
        if (beat | go)
          err_r <= (go & reg_err[1] & ~err_cur[1]) ? reg_err : err_cur;
        if (beat)
          acc <= do_read ? rplace[DW-1:0] : {DW{1'b0}};
        else if (go & ~wr_r)
          acc <= acc | rplace[DW-1:0];
     end

   // all fields but opcode and error are those of the request
   assign udev_resp_cmd = {hdr_hi, err_r, hdr_lo, rop_r};

   assign udev_resp_data = acc & {DW{~err_r[1]}};

endmodule

//#####################################################################
// DEMO TESTBENCH
//#####################################################################

`ifdef TB_UMI_REGIF

module tb();
 `include "umi_messages.vh"

   parameter integer RW = 32;
   parameter integer RAW = 32;
   parameter integer DW = 64;
   parameter integer AW = 64;
   parameter integer CW = 32;
   parameter integer CTRLW = 8;
   parameter integer REGS = 512;
   parameter integer PERIOD = 2;
   parameter integer TIMEOUT = PERIOD * 100;

   //######################################
   // TEST
   //######################################

   // stimulus signals
   reg             nreset;
   reg             clk;
   reg             sel_read;

   wire [CW-1:0]   udev_req_cmd;
   reg [DW-1:0]    udev_req_data;
   reg [AW-1:0]    udev_req_dstaddr;
   reg [AW-1:0]    udev_req_srcaddr;
   reg             udev_req_valid;
   reg             udev_resp_ready;

   // control block
   initial
     begin
        $timeformat(-9, 0, " ns", 20);
        $dumpfile("dump.vcd");
        $dumpvars();
        #(TIMEOUT)
        $finish;
     end

   // reset init
   initial
     begin
        #(1)
        nreset = 'b0;
        clk = 'b0;
        #(PERIOD * 10)
        nreset = 1'b1;
     end

   // clock
   always
     #(PERIOD/2) clk = ~clk;

   // legal valid generator
   always @(posedge clk or negedge nreset)
     if(~nreset)
       begin
          udev_req_valid  <= 1'b0;
       end
     else if(~udev_req_valid | (udev_req_valid & udev_req_ready))
       begin
          udev_req_valid <= $random;
       end

   // pushback
   always @(posedge clk)
     udev_resp_ready <= $random;

   // write/read generator
   always @(posedge clk or negedge nreset)
     if(~nreset)
       begin
          udev_req_data <='b0;
          udev_req_dstaddr <='b0;
          udev_req_srcaddr <='b0;
          sel_read <='b0;
       end
     else if(udev_req_valid & udev_req_ready)
       begin
          sel_read <= ~sel_read;
          udev_req_data    <= sel_read ? udev_req_data + 'h4 : udev_req_data;
          udev_req_dstaddr <= sel_read ? udev_req_dstaddr + 'h4 : udev_req_dstaddr;
          udev_req_srcaddr <= sel_read ? udev_req_srcaddr + 'h4 : udev_req_srcaddr;
       end

   // flip-flopping write-read pattern
   assign udev_req_cmd = sel_read ? {24'b0, 3'b011, UMI_REQ_READ}:
                                    {24'b0, 3'b011, UMI_REQ_WRITE};

   // reverse lookup
   reg [127:0] 	  ascii;
    always @*
      begin
         ascii = "unknown";
         if (udev_resp_cmd[4:0]==UMI_RESP_READ)   ascii = "UMI_RESP_READ";
         if (udev_resp_cmd[4:0]==UMI_RESP_WRITE)  ascii = "UMI_RESP_WRITE";
      end

   // capture responses
   always @ (posedge clk)
     if (udev_resp_valid & udev_resp_ready)
       $display("(response) addr=%h, data=%h, cmd=%s",
                udev_resp_srcaddr, udev_resp_data, ascii);

   //######################################
   // DUT
   //######################################

   wire [RW-1:0]       reg_rdata;
   /*AUTOWIRE*/
   // Beginning of automatic wires (for undeclared instantiated-module outputs)
   wire [RAW-1:0]       reg_addr;
   wire [1:0]           reg_prot;
   wire                 reg_read;
   wire [RW-1:0]        reg_wdata;
   wire                 reg_write;
   wire [RW/8-1:0]      reg_wstrb;
   wire                 udev_req_ready;
   wire [CW-1:0]        udev_resp_cmd;
   wire [DW-1:0]        udev_resp_data;
   wire [AW-1:0]        udev_resp_dstaddr;
   wire [AW-1:0]        udev_resp_srcaddr;
   wire                 udev_resp_valid;
   // End of automatics
   umi_regif #(.RAW(RAW),
               .RW(RW),
               .AW(AW),
               .DW(DW),
               .CW(CW))
   umi_regif (.reg_ready        (1'b1),
              .reg_err(2'b0),
              /*AUTOINST*/
              // Outputs
              .udev_req_ready   (udev_req_ready),
              .udev_resp_valid  (udev_resp_valid),
              .udev_resp_cmd    (udev_resp_cmd[CW-1:0]),
              .udev_resp_dstaddr(udev_resp_dstaddr[AW-1:0]),
              .udev_resp_srcaddr(udev_resp_srcaddr[AW-1:0]),
              .udev_resp_data   (udev_resp_data[DW-1:0]),
              .reg_write        (reg_write),
              .reg_read         (reg_read),
              .reg_addr         (reg_addr[RAW-1:0]),
              .reg_wdata        (reg_wdata[RW-1:0]),
              .reg_wstrb        (reg_wstrb[RW/8-1:0]),
              .reg_prot         (reg_prot[1:0]),
              // Inputs
              .clk              (clk),
              .nreset           (nreset),
              .udev_req_valid   (udev_req_valid),
              .udev_req_cmd     (udev_req_cmd[CW-1:0]),
              .udev_req_dstaddr (udev_req_dstaddr[AW-1:0]),
              .udev_req_srcaddr (udev_req_srcaddr[AW-1:0]),
              .udev_req_data    (udev_req_data[DW-1:0]),
              .udev_resp_ready  (udev_resp_ready),
              .reg_rdata        (reg_rdata[RW-1:0]));

   //######################################
   // MEMORY
   //######################################

   reg     [RW-1:0] regs[REGS-1:0];

   integer             b;

   always @(posedge clk)
     if(reg_write)
       for (b = 0; b < RW/8; b = b + 1)
         if (reg_wstrb[b])
           regs[reg_addr[2+:$clog2(REGS)]][8*b+:8] <= reg_wdata[8*b+:8];

   assign reg_rdata[RW-1:0] = regs[reg_addr[2+:$clog2(REGS)]];

endmodule

`endif
