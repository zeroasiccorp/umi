/*******************************************************************************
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
 * - UMI device endpoint in front of a memory-like device (loc_*).
 * - The device takes one access per cycle inside one DW/8-byte aligned
 *   bus word: loc_addr is the byte address, loc_size and loc_len give
 *   (loc_len+1)*2^loc_size bytes, loc_wrdata is LSB aligned, and
 *   loc_rddata returns LSB aligned the cycle after loc_read.
 * - Any read is served: a read of any length or alignment is held on
 *   the request port while the endpoint makes one device access per bus
 *   word it covers, each answered by one RESP_RD packet (README 4.1.1:
 *   LEN per packet, DA advanced, EOM on the last). udev_req_ready rises
 *   with the last access.
 * - A write packet (at most DW/8 bytes) that crosses a bus word boundary
 *   is written in two accesses and answered by one RESP_WR. Every write
 *   packet is answered (EOM copied), so a split write message gets a
 *   split response.
 * - Atomics are one access.
 * - A read, write or atomic the endpoint cannot execute gets DEVERR with
 *   no data and no device access, all other fields as in the request
 *   (README 3.4.2, 3.4.3, 3.4.6); such a posted write is dropped
 *   (README 3.4.4): 2^SIZE > DW/8, an address not aligned to the
 *   operand size (2^SIZE, 2^(SIZE-1) for CAS), or a CAS with SIZE = 0.
 * - REQ_RDMA, REQ_ERROR, REQ_LINK, REQ_USER, REQ_FUTURE and responses are
 *   taken and dropped without a response (README 3.4.5, 3.4.7, 3.4.8).
 * - Exclusive access (README 3.3.8):
 *   - EXEN=0: no exclusive access support, EX is ignored. An exclusive
 *     read or write is executed as a normal one and returns ERR=OK.
 *   - EXEN=1: one reservation per HOSTID (umi_exclusive). An exclusive
 *     read returns ERR=EXOK, an exclusive write is written and returns
 *     ERR=EXOK only with a matching reservation, otherwise it returns
 *     ERR=OK and is not written. A write or atomic to a DW/8 byte row
 *     clears all reservations in that row. An exclusive request with
 *     LEN!=0, a misaligned address or 2^SIZE > DW/8 returns ERR=DEVERR,
 *     no data, and is not written.
 *   - EXAW is the number of address bits compared by the reservation
 *     monitor. Set it to the address width of the memory behind the
 *     endpoint, so that aliased addresses map to the same row.
 *   - The device behind the endpoint must not be written by any other
 *     path while EXEN=1.
 *
 ******************************************************************************/

module umi_endpoint
  #(// standard parameters
    parameter      CW = 32,
    parameter      AW = 64,
    parameter      DW = 256,
    // exclusive access
    parameter      EXEN = 0,  // 1=exclusive access support
    parameter      EXAW = AW) // address bits compared by the monitor
   (// ctrl
    input           nreset,
    input           clk,
    // Device port
    input           udev_req_valid,
    input [CW-1:0]  udev_req_cmd,
    input [AW-1:0]  udev_req_dstaddr,
    input [AW-1:0]  udev_req_srcaddr,
    input [DW-1:0]  udev_req_data,
    output          udev_req_ready,
    output          udev_resp_valid,
    output [CW-1:0] udev_resp_cmd,
    output [AW-1:0] udev_resp_dstaddr,
    output [AW-1:0] udev_resp_srcaddr,
    output [DW-1:0] udev_resp_data,
    input           udev_resp_ready,
    // Memory interface
    output [AW-1:0] loc_addr,   // memory address
    output          loc_write,  // write enable
    output          loc_read,   // read request
    output          loc_atomic, // atomic request
    output [7:0]    loc_opcode, // opcode
    output [2:0]    loc_size,   // size
    output [7:0]    loc_len,    // len
    output [7:0]    loc_atype, // atomic type
    output [DW-1:0] loc_wrdata, // data to write
    input [DW-1:0]  loc_rddata, // data response
    input           loc_ready   // device is ready
    );

`include "umi_messages.vh"

   localparam NB  = DW / 8;              // bytes per bus word
   localparam LNB = $clog2(NB);
   localparam LNX = (LNB > 0) ? LNB : 1; // offset select width (DW=8: 1)

   localparam [15:0] NB16  = NB[15:0];
   localparam [2:0]  LNB3  = LNB[2:0];

   /*AUTOWIRE*/
   // Beginning of automatic wires (for undeclared instantiated-module outputs)
   wire                 cmd_atomic;
   wire                 cmd_atomic_add;
   wire                 cmd_atomic_and;
   wire                 cmd_atomic_max;
   wire                 cmd_atomic_maxu;
   wire                 cmd_atomic_min;
   wire                 cmd_atomic_minu;
   wire                 cmd_atomic_or;
   wire                 cmd_atomic_swap;
   wire                 cmd_atomic_xor;
   wire                 cmd_error;
   wire                 cmd_future0;
   wire                 cmd_future0_resp;
   wire                 cmd_future1_resp;
   wire                 cmd_invalid;
   wire                 cmd_link;
   wire                 cmd_link_resp;
   wire                 cmd_rdma;
   wire                 cmd_read;
   wire                 cmd_read_resp;
   wire                 cmd_request;
   wire                 cmd_response;
   wire                 cmd_user0;
   wire                 cmd_user0_resp;
   wire                 cmd_user1_resp;
   wire                 cmd_write;
   wire                 cmd_write_posted;
   wire                 cmd_write_resp;
   wire                 loc_eof;
   wire                 loc_eom;
   wire                 loc_ex;
   wire [4:0]           loc_hostid;
   wire [1:0]           loc_prot;
   wire [3:0]           loc_qos;
   wire [1:0]           loc_user;
   wire [23:0]          loc_user_extended;
   wire [CW-1:0]        packet_cmd;
   wire [7:0]           req_len;
   wire [2:0]           req_size;
   // End of automatics

   // local regs
   reg                  loc_resp_vld;
   wire                 loc_vld_out;
   reg                  loc_vld_keep;
   reg [CW-1:0]         loc_cmd_out;
   reg [AW-1:0]         loc_dstaddr_out;
   reg [AW-1:0]         loc_srcaddr_out;
   reg [DW-1:0]         loc_data_keep;
   wire [DW-1:0]        loc_data_out;

   // local wires
   wire                 request_stall;
   wire                 loc_resp;
   wire [4:0]           cmd_opcode;
   wire                 ex_req;
   wire                 ex_bad;
   wire                 ex_ok;
   wire [1:0]           ex_err;
   reg                  ex_deverr_r;
   reg                  resp_rd_r;
   wire [DW-1:0]        loc_rddata_m;

   // read sequencer: bytes of the held request already accessed
   reg [15:0]           off_r;
   wire [15:0]          req_bytes;
   wire                 req_big;
   wire [2:0]           op_size;
   wire                 req_cas;
   wire                 req_mis;
   wire                 bad;
   wire                 seq;
   wire [AW-1:0]        cur_addr;
   wire [15:0]          word_off;
   wire [15:0]          to_end;
   wire [15:0]          rem;
   wire [15:0]          beat_bytes;
   wire [15:0]          beat_words;
   wire [7:0]           beat_len;
   wire                 last;
   wire                 go;
   wire [7:0]           resp_len;
   wire                 resp_eom;
   wire [1:0]           resp_err;

   //########################
   // UMI UNPACK
   //########################

   /* umi_unpack AUTO_TEMPLATE(
    .packet_\(.*\)   (udev_req_\1[]),
    .cmd_err         (),
    .cmd_size        (req_size[]),
    .cmd_len         (req_len[]),
    .cmd_\(.*\)      (loc_\1[]),
    );
    */

   umi_unpack #(.CW(CW))
   umi_unpack(/*AUTOINST*/
              // Outputs
              .cmd_opcode       (loc_opcode[4:0]),       // Templated
              .cmd_size         (req_size[2:0]),         // Templated
              .cmd_len          (req_len[7:0]),          // Templated
              .cmd_atype        (loc_atype[7:0]),        // Templated
              .cmd_qos          (loc_qos[3:0]),          // Templated
              .cmd_prot         (loc_prot[1:0]),         // Templated
              .cmd_eom          (loc_eom),               // Templated
              .cmd_eof          (loc_eof),               // Templated
              .cmd_ex           (loc_ex),                // Templated
              .cmd_user         (loc_user[1:0]),         // Templated
              .cmd_user_extended(loc_user_extended[23:0]), // Templated
              .cmd_err          (),                      // Templated
              .cmd_hostid       (loc_hostid[4:0]),       // Templated
              // Inputs
              .packet_cmd       (udev_req_cmd[CW-1:0])); // Templated

   assign loc_opcode[7:5] = 'b0;

   /* umi_decode AUTO_TEMPLATE(
    .command (udev_req_cmd[]),
    );*/
   umi_decode #(.CW(CW))
   umi_decode(/*AUTOINST*/
              // Outputs
              .cmd_invalid      (cmd_invalid),
              .cmd_request      (cmd_request),
              .cmd_response     (cmd_response),
              .cmd_read         (cmd_read),
              .cmd_write        (cmd_write),
              .cmd_write_posted (cmd_write_posted),
              .cmd_rdma         (cmd_rdma),
              .cmd_atomic       (cmd_atomic),
              .cmd_user0        (cmd_user0),
              .cmd_future0      (cmd_future0),
              .cmd_error        (cmd_error),
              .cmd_link         (cmd_link),
              .cmd_read_resp    (cmd_read_resp),
              .cmd_write_resp   (cmd_write_resp),
              .cmd_user0_resp   (cmd_user0_resp),
              .cmd_user1_resp   (cmd_user1_resp),
              .cmd_future0_resp (cmd_future0_resp),
              .cmd_future1_resp (cmd_future1_resp),
              .cmd_link_resp    (cmd_link_resp),
              .cmd_atomic_add   (cmd_atomic_add),
              .cmd_atomic_and   (cmd_atomic_and),
              .cmd_atomic_or    (cmd_atomic_or),
              .cmd_atomic_xor   (cmd_atomic_xor),
              .cmd_atomic_max   (cmd_atomic_max),
              .cmd_atomic_min   (cmd_atomic_min),
              .cmd_atomic_maxu  (cmd_atomic_maxu),
              .cmd_atomic_minu  (cmd_atomic_minu),
              .cmd_atomic_swap  (cmd_atomic_swap),
              // Inputs
              .command          (udev_req_cmd[CW-1:0])); // Templated

   //############################
   //# Bus word sequencer
   //############################

   // bytes in the request, (LEN+1)*2^SIZE (at most 256 * 128)
   assign req_bytes = ({8'h00, req_len[7:0]} + 16'd1) << req_size[2:0];

   // a word of 2^SIZE wider than the bus cannot be split into bus words
   assign req_big   = (req_size[2:0] > LNB3);

   // operand size: 2^SIZE, a CAS operand is half of that (README 3.4.6)
   assign req_cas   = cmd_atomic & (loc_atype[7:0] == UMI_REQ_ATOMICCAS);
   assign op_size   = req_cas ? (req_size[2:0] - 3'd1) : req_size[2:0];

   // the address must be aligned to the operand size (README 3.1, 3.4.6)
   assign req_mis   = |(udev_req_dstaddr[6:0] & ~(7'h7F << op_size[2:0]));

   // a read, write or atomic the endpoint cannot execute: DEVERR with no
   // data and no device access (a posted one is dropped, README 3.4.4)
   assign bad       = req_big | req_mis |
                      (req_cas & (req_size[2:0] == 3'd0));

   // reads and writes step through the bus words they cover
   assign seq       = (cmd_read | cmd_write | cmd_write_posted) & ~bad;

   // the access of this cycle: from the current address to the end of its
   // bus word, or to the end of the request
   assign cur_addr   = udev_req_dstaddr[AW-1:0] + {{(AW-16){1'b0}}, off_r[15:0]};
   // byte offset in the bus word (always 0 when a bus word is one byte)
   assign word_off   = (NB == 1) ? 16'd0 : {{(16-LNX){1'b0}}, cur_addr[LNX-1:0]};
   assign to_end     = NB16 - word_off;
   assign rem        = req_bytes[15:0] - off_r[15:0];
   assign beat_bytes = (rem > to_end) ? to_end : rem;
   assign beat_words = (beat_bytes >> req_size[2:0]) - 16'd1;
   assign beat_len   = beat_words[7:0];
   assign last       = ~seq | (beat_bytes == rem);

   // an access is made when the device and the response path can take it
   assign go         = udev_req_valid & loc_ready & ~request_stall;

   always @(posedge clk or negedge nreset)
     if (!nreset)
       off_r[15:0] <= 16'd0;
     else if (go)
       off_r[15:0] <= last ? 16'd0 : (off_r[15:0] + beat_bytes[15:0]);

   assign loc_addr[AW-1:0]   = cur_addr[AW-1:0];
   assign loc_size[2:0]      = req_size[2:0];
   assign loc_len[7:0]       = seq ? beat_len[7:0] : req_len[7:0];
   // the second access of a split write takes the data past the first
   assign loc_wrdata[DW-1:0] = (NB == 1) ? udev_req_data[DW-1:0] :
                               (udev_req_data[DW-1:0] >> {off_r[LNX-1:0], 3'b000});

   assign loc_read   = cmd_read & ~bad & udev_req_valid & ~request_stall;
   assign loc_write  = (cmd_write | cmd_write_posted) & ~bad &
                       udev_req_valid & ~request_stall &
                       ~((EXEN != 0) & cmd_write & loc_ex & (ex_err[1:0] != 2'b01));
   assign loc_atomic = cmd_atomic & ~bad & udev_req_valid & ~request_stall;

   // a read is answered per access, a write and an atomic once
   assign loc_resp   = (cmd_read | ((cmd_write | cmd_atomic) & last)) & go;

   // the response packet of this access (README 4.1.1). A DEVERR response
   // keeps the request's fields, an atomic's ATYPE included (README 3.4.6)
   assign resp_len   = (cmd_read & seq)   ? beat_len[7:0] :
                       (cmd_atomic & bad) ? loc_atype[7:0] :
                                            req_len[7:0];
   assign resp_eom   = loc_eom & last;
   assign resp_err   = bad ? 2'b10 : ex_err[1:0];

   //############################
   //# Exclusive Access
   //############################

   // exclusive read and exclusive write, single word, size aligned
   assign ex_req   = loc_ex & (cmd_read | cmd_write);
   assign ex_bad   = (req_len[7:0] != 8'h00) |
                     ({29'b0,req_size[2:0]} > $clog2(DW/8)) |
                     (|(udev_req_dstaddr[AW-1:0] & ~({AW{1'b1}} << req_size[2:0])));

   // response error code, an exclusive write is only written on EXOK
   assign ex_err[1:0] = ((EXEN == 0) | ~ex_req) ? 2'b00 :
                        ex_bad                  ? 2'b10 :
                        (cmd_read | ex_ok)      ? 2'b01 :
                                                  2'b00;

   // only a read or an atomic without DEVERR carries data (README 3.4.12:
   // RESP_WR has no data)
   always @(posedge clk or negedge nreset)
     if (!nreset)
       begin
          ex_deverr_r <= 1'b0;
          resp_rd_r   <= 1'b0;
       end
     else if (loc_resp)
       begin
          ex_deverr_r <= resp_err[1];
          resp_rd_r   <= cmd_read | cmd_atomic;
       end

   assign loc_rddata_m[DW-1:0] = loc_rddata[DW-1:0] &
                                 {DW{~ex_deverr_r & resp_rd_r}};

   generate
      if (EXEN != 0)
        begin : g_exen
           // exclusive request accepted
           wire ex_valid = ex_req & ~ex_bad & udev_req_valid & udev_req_ready;

           umi_exclusive #(.AW (EXAW),
                      .GW ($clog2(DW/8)))
           umi_exclusive(// Outputs
                    .ex_ok     (ex_ok),
                    // Inputs
                    .clk       (clk),
                    .nreset    (nreset),
                    .ex_valid  (ex_valid),
                    .ex_write  (cmd_write),
                    .ex_hostid (loc_hostid[4:0]),
                    .ex_addr   (loc_addr[EXAW-1:0]),
                    .ex_size   (loc_size[2:0]),
                    .wr_valid  ((loc_write | loc_atomic) & loc_ready),
                    .wr_addr   (loc_addr[EXAW-1:$clog2(DW/8)]));
        end
      else
        begin : g_noexen
           assign ex_ok = 1'b0;
        end
   endgenerate

   //############################
   //# Outgoing Transaction
   //############################

   // the request is taken with its last access
   assign udev_req_ready = loc_ready & ~request_stall & last;

   //#############################
   //# Pipeline Packet
   //##############################
   // Amir - outputs should be sampled when the read command is accepted
   // Read data only arrives one cycle after the read is accepted

   assign cmd_opcode[4:0] = (cmd_read | cmd_atomic) ? UMI_RESP_READ : UMI_RESP_WRITE;

   /* umi_pack AUTO_TEMPLATE(
    .cmd_err    (resp_err[]),
    .cmd_len    (resp_len[]),
    .cmd_eom    (resp_eom),
    .cmd_\(.*\) (loc_\1[]),
    .cmd_opcode (cmd_opcode[]),
    );
    */

   // pack up the packet
   umi_pack #(.CW(CW))
   umi_pack(/*AUTOINST*/
            // Outputs
            .packet_cmd         (packet_cmd[CW-1:0]),
            // Inputs
            .cmd_opcode         (cmd_opcode[4:0]),       // Templated
            .cmd_size           (loc_size[2:0]),         // Templated
            .cmd_len            (resp_len[7:0]),         // Templated
            .cmd_atype          (loc_atype[7:0]),        // Templated
            .cmd_prot           (loc_prot[1:0]),         // Templated
            .cmd_qos            (loc_qos[3:0]),          // Templated
            .cmd_eom            (resp_eom),              // Templated
            .cmd_eof            (loc_eof),               // Templated
            .cmd_user           (loc_user[1:0]),         // Templated
            .cmd_err            (resp_err[1:0]),         // Templated
            .cmd_ex             (loc_ex),                // Templated
            .cmd_hostid         (loc_hostid[4:0]),       // Templated
            .cmd_user_extended  (loc_user_extended[23:0])); // Templated

   // Response pipeline
   // If a request was accepted the local device will respond the next cycle
   // When response ready is de-asserted need to latch the response and block
   // additional requests
   always @(posedge clk or negedge nreset)
     if (!nreset)
       loc_resp_vld <= 1'b0;
     else
       loc_resp_vld <= loc_resp;

   always @ (posedge clk or negedge nreset)
     if (!nreset)
       begin
          loc_cmd_out[CW-1:0]     <= {CW{1'b0}};
          loc_dstaddr_out[AW-1:0] <= {AW{1'b0}};
          loc_srcaddr_out[AW-1:0] <= {AW{1'b0}};
       end
     else if (loc_resp)
       begin
          loc_cmd_out[CW-1:0]     <= packet_cmd[CW-1:0];
          // a read packet goes to the requester address of its bytes
          loc_dstaddr_out[AW-1:0] <= udev_req_srcaddr[AW-1:0] +
                                     (cmd_read ? {{(AW-16){1'b0}}, off_r[15:0]} :
                                                 {AW{1'b0}});
          loc_srcaddr_out[AW-1:0] <= cmd_read ? cur_addr[AW-1:0] :
                                                udev_req_dstaddr[AW-1:0];
       end

   // Data storage in case ready is low (at the response cycle)
   always @(posedge clk or negedge nreset)
     if (!nreset)
       loc_data_keep[DW-1:0] <= {DW{1'b0}};
     else if (loc_resp_vld)
       loc_data_keep[DW-1:0] <= loc_rddata_m[DW-1:0];

   // Valid set-clear
   always @(posedge clk or negedge nreset)
     if (!nreset)
       loc_vld_keep <= 1'b0;
     else if (loc_resp_vld & ~udev_resp_ready)
       loc_vld_keep <= 1'b1;
     else if (udev_resp_ready)
       loc_vld_keep <= 1'b0;

   assign loc_vld_out = loc_resp_vld | loc_vld_keep;

   assign loc_data_out[DW-1:0] = loc_resp_vld ? loc_rddata_m[DW-1:0] : loc_data_keep[DW-1:0];

   assign request_stall = loc_vld_out & ~udev_resp_ready;

   // Final outputs
   assign udev_resp_valid           = loc_vld_out;
   assign udev_resp_cmd[CW-1:0]     = loc_cmd_out;
   assign udev_resp_dstaddr[AW-1:0] = loc_dstaddr_out;
   assign udev_resp_srcaddr[AW-1:0] = loc_srcaddr_out;
   assign udev_resp_data[DW-1:0]    = loc_data_out;

`ifndef SYNTHESIS
   // Poor man's coverage points
   wire req_no_rdy = (loc_read | loc_write) & ~request_stall & ~udev_resp_ready;
   wire resp_no_rdy = loc_resp_vld & ~udev_resp_ready;
   wire b2b = (loc_read | loc_write) & ~request_stall & loc_resp_vld;
   wire b2b_stall = (loc_read | loc_write) & request_stall & loc_resp_vld;
`endif

endmodule // umi_endpoint
// Local Variables:
// verilog-library-directories:(".")
// End:
