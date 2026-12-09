/*******************************************************************************
 * Copyright 2026 Zero ASIC Corporation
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
 * - Randomized self-checking testbench for umi_regif against a byte
 *   model of the register space.
 * - Requests: reads, writes, posted writes, atomics, RDMA and a response
 *   opcode; SIZE 0 to 7, LEN 0 to 7, misaligned addresses, EX set,
 *   addresses inside and outside the group (GRPAW != 0).
 * - Random request valid, udev_resp_ready and reg_ready. The register at
 *   byte 0x80 answers every cycle with reg_err = DEVERR.
 * - Checked: every response (cmd, data, dstaddr, srcaddr) against the
 *   model in order; response held while not taken; no register cycle
 *   without reg_ready, without strobes or at an unaligned address; the
 *   register space against the model at the end.
 * - Prints "PASSED" or "FAILED" and the error count.
 *
 * Run (Icarus, from this directory):
 *   iverilog -g2005 -I ../../include -o tb.vvp tb_umi_regif.v \
 *            ../rtl/umi_regif.v
 *   vvp tb.vvp                       # expect: PASSED
 * Parameters: -P tb_umi_regif.RW=64 -P tb_umi_regif.DW=128 ... (RW, DW,
 * SAFE, GRPAW, N, SEED).
 *
 ******************************************************************************/

`timescale 1ns / 1ps

module tb_umi_regif;

`include "umi_messages.vh"

   parameter RW    = 32;
   parameter DW    = 64;
   parameter SAFE  = 1;
   parameter GRPAW = 0;
   parameter N     = 4000;  // requests
   parameter SEED  = 1;

   localparam CW        = 32;
   localparam AW        = 64;
   localparam RAW       = 16;
   localparam MB        = 256; // modelled bytes
   localparam GRPOFFSET = 24;
   localparam GRPID     = 5;
   localparam RB        = RW / 8;

   reg              clk;
   reg              nreset;
   reg              udev_req_valid;
   reg [CW-1:0]     udev_req_cmd;
   reg [AW-1:0]     udev_req_dstaddr;
   reg [AW-1:0]     udev_req_srcaddr;
   reg [DW-1:0]     udev_req_data;
   reg              udev_resp_ready;
   reg              reg_ready;
   reg [1:0]        reg_err;

   wire             udev_req_ready;
   wire             udev_resp_valid;
   wire [CW-1:0]    udev_resp_cmd;
   wire [AW-1:0]    udev_resp_dstaddr;
   wire [AW-1:0]    udev_resp_srcaddr;
   wire [DW-1:0]    udev_resp_data;
   wire             reg_write;
   wire             reg_read;
   wire [RAW-1:0]   reg_addr;
   wire [RW-1:0]    reg_wdata;
   wire [RB-1:0]    reg_wstrb;
   wire [1:0]       reg_prot;
   wire [RW-1:0]    reg_rdata;

   // device register space and reference model
   reg [7:0]        dmem [0:MB-1];
   reg [7:0]        mmem [0:MB-1];

   // expected responses, in order
   reg [CW-1:0]     exp_cmd  [0:N-1];
   reg [AW-1:0]     exp_dst  [0:N-1];
   reg [AW-1:0]     exp_src  [0:N-1];
   reg [DW-1:0]     exp_data [0:N-1];

   integer          qw;
   integer          qr;
   integer          errs;
   integer          sent;
   integer          b;
   integer          k;
   integer          seed;
   integer          r;

   // previous-cycle response, for the hold check
   reg              rv_q;
   reg              rr_q;
   reg [CW-1:0]     rc_q;
   reg [DW-1:0]     rd_q;

   // model scratch
   reg [4:0]        m_op;
   reg [2:0]        m_size;
   reg [7:0]        m_len;
   reg              m_ex;
   integer          m_nb;
   integer          m_a;
   reg              m_match;
   reg              m_shape;
   reg              m_rd;
   reg              m_wr;
   reg              m_resp;
   reg              m_devfail;
   reg [1:0]        m_err;
   reg [DW-1:0]     m_data;

   // stimulus scratch
   reg [4:0]        op;
   reg [2:0]        sz;
   reg [7:0]        ln;
   reg [AW-1:0]     addr;
   reg [CW-1:0]     cmd;
   reg [DW-1:0]     data;

   genvar           g;

   //######################################
   // DUT
   //######################################

   umi_regif #(.RW(RW),
               .RAW(RAW),
               .GRPOFFSET(GRPOFFSET),
               .GRPAW(GRPAW),
               .GRPID(GRPID),
               .SAFE(SAFE),
               .CW(CW),
               .AW(AW),
               .DW(DW))
   umi_regif(.clk               (clk),
             .nreset            (nreset),
             .udev_req_valid    (udev_req_valid),
             .udev_req_cmd      (udev_req_cmd),
             .udev_req_dstaddr  (udev_req_dstaddr),
             .udev_req_srcaddr  (udev_req_srcaddr),
             .udev_req_data     (udev_req_data),
             .udev_req_ready    (udev_req_ready),
             .udev_resp_valid   (udev_resp_valid),
             .udev_resp_cmd     (udev_resp_cmd),
             .udev_resp_dstaddr (udev_resp_dstaddr),
             .udev_resp_srcaddr (udev_resp_srcaddr),
             .udev_resp_data    (udev_resp_data),
             .udev_resp_ready   (udev_resp_ready),
             .reg_write         (reg_write),
             .reg_read          (reg_read),
             .reg_addr          (reg_addr),
             .reg_wdata         (reg_wdata),
             .reg_wstrb         (reg_wstrb),
             .reg_prot          (reg_prot),
             .reg_rdata         (reg_rdata),
             .reg_err           (reg_err),
             .reg_ready         (reg_ready));

   //######################################
   // Device
   //######################################

   generate
      for (g = 0; g < RB; g = g + 1)
        begin : g_rd
           assign reg_rdata[8*g+:8] = dmem[(reg_addr + g) % MB];
        end
   endgenerate

   always @ (posedge clk)
     if (reg_write)
       for (b = 0; b < RB; b = b + 1)
         if (reg_wstrb[b])
           dmem[(reg_addr + b) % MB] <= reg_wdata[8*b+:8];

   // the register at byte 0x80 always reports DEVERR
   always @ (*)
     reg_err = ((reg_write | reg_read) && ((reg_addr % MB) == 'h80)) ?
               2'b10 : 2'b00;

   //######################################
   // Register interface checks
   //######################################

   always @ (posedge clk)
     if (nreset && (reg_write | reg_read))
       begin
          if ((reg_addr % RB) != 0)
            begin
               errs = errs + 1;
               $display("ERROR: unaligned reg_addr %h", reg_addr);
            end
          if (!reg_ready)
            begin
               errs = errs + 1;
               $display("ERROR: register cycle without reg_ready");
            end
          if (reg_wstrb == 0)
            begin
               errs = errs + 1;
               $display("ERROR: register cycle without strobes");
            end
       end

   //######################################
   // Response checks
   //######################################

   // a response not taken is held unchanged
   always @ (posedge clk)
     begin
        if (nreset & rv_q & ~rr_q)
          if (!udev_resp_valid || (udev_resp_cmd != rc_q) ||
              (udev_resp_data != rd_q))
            begin
               errs = errs + 1;
               $display("ERROR: response changed while not taken");
            end
        rv_q <= udev_resp_valid;
        rr_q <= udev_resp_ready;
        rc_q <= udev_resp_cmd;
        rd_q <= udev_resp_data;
     end

   always @ (posedge clk)
     if (nreset & udev_resp_valid & udev_resp_ready)
       begin
          if (qr >= qw)
            begin
               errs = errs + 1;
               $display("ERROR: unexpected response %h", udev_resp_cmd);
            end
          else
            begin
               if ((udev_resp_cmd !== exp_cmd[qr]) ||
                   (udev_resp_data !== exp_data[qr]) ||
                   (udev_resp_dstaddr !== exp_dst[qr]) ||
                   (udev_resp_srcaddr !== exp_src[qr]))
                 begin
                    errs = errs + 1;
                    $display("ERROR: response %0d cmd %h/%h data %h/%h",
                             qr, udev_resp_cmd, exp_cmd[qr],
                             udev_resp_data, exp_data[qr]);
                    $display("       dstaddr %h/%h srcaddr %h/%h",
                             udev_resp_dstaddr, exp_dst[qr],
                             udev_resp_srcaddr, exp_src[qr]);
                 end
               qr = qr + 1;
            end
       end

   //######################################
   // Reference model, updated at accept
   //######################################

   always @ (posedge clk)
     if (nreset & udev_req_valid & udev_req_ready)
       begin
          m_op    = udev_req_cmd[4:0];
          m_size  = udev_req_cmd[7:5];
          m_len   = udev_req_cmd[15:8];
          m_ex    = udev_req_cmd[24];
          m_nb    = (m_len + 1) << m_size;
          m_a     = udev_req_dstaddr % MB;
          m_match = (GRPAW == 0) ||
                    (udev_req_dstaddr[GRPOFFSET+:8] == GRPID);
          m_shape = (m_nb <= DW/8) &&
                    ((udev_req_dstaddr % (1 << m_size)) == 0) &&
                    (!m_ex || (m_len == 0));
          m_rd    = (m_op == UMI_REQ_READ) && m_match && m_shape;
          m_wr    = (((m_op == UMI_REQ_WRITE) && !m_ex) ||
                     (m_op == UMI_REQ_POSTED)) && m_match && m_shape;
          m_resp  = (m_op == UMI_REQ_READ) || (m_op == UMI_REQ_WRITE) ||
                    (m_op == UMI_REQ_ATOMIC);
          m_err   = !m_resp  ? 2'b00 :
                    !m_match ? 2'b11 :
                    ((m_op == UMI_REQ_ATOMIC) || !m_shape) ? 2'b10 : 2'b00;
          // device error when the access touches the register at 0x80
          m_devfail = 1'b0;
          if (m_rd | m_wr)
            for (k = 0; k < m_nb; k = k + 1)
              if ((((m_a + k) % MB) & ~(RB - 1)) == 'h80)
                m_devfail = 1'b1;
          if ((m_err == 2'b00) && m_devfail)
            m_err = 2'b10;
          m_data = {DW{1'b0}};
          if (m_rd)
            for (k = 0; k < m_nb; k = k + 1)
              m_data[8*k+:8] = mmem[(m_a + k) % MB];
          if (m_wr)
            for (k = 0; k < m_nb; k = k + 1)
              mmem[(m_a + k) % MB] = udev_req_data[8*k+:8];
          if (m_err[1])
            m_data = {DW{1'b0}};
          if (m_resp)
            begin
               exp_cmd[qw]  = {udev_req_cmd[31:27], m_err,
                               udev_req_cmd[24:5],
                               (m_op == UMI_REQ_WRITE) ? UMI_RESP_WRITE :
                                                         UMI_RESP_READ};
               exp_dst[qw]  = udev_req_srcaddr;
               exp_src[qw]  = udev_req_dstaddr;
               exp_data[qw] = m_data;
               qw = qw + 1;
            end
       end

   //######################################
   // Stimulus
   //######################################

   initial
     begin
        clk = 1'b0;
        forever #5 clk = ~clk;
     end

   initial
     begin
        seed = SEED;
        qw   = 0;
        qr   = 0;
        errs = 0;
        sent = 0;
        rv_q = 1'b0;
        rr_q = 1'b0;
        for (b = 0; b < MB; b = b + 1)
          begin
             dmem[b] = b;
             mmem[b] = b;
          end
        nreset          = 1'b0;
        udev_req_valid  = 1'b0;
        udev_req_cmd    = {CW{1'b0}};
        udev_req_dstaddr = {AW{1'b0}};
        udev_req_srcaddr = {AW{1'b0}};
        udev_req_data   = {DW{1'b0}};
        udev_resp_ready = 1'b0;
        reg_ready       = 1'b1;
        repeat (3) @ (posedge clk);
        nreset <= 1'b1;
        repeat (2) @ (posedge clk);
        while (sent < N)
          begin
             @ (posedge clk);
             udev_resp_ready <= ({$random(seed)} % 4) != 0;
             reg_ready       <= ({$random(seed)} % 5) != 0;
             if (!udev_req_valid || udev_req_ready)
               begin
                  if (udev_req_valid & udev_req_ready)
                    sent = sent + 1;
                  if ((({$random(seed)} % 3) != 0) && (sent < N))
                    begin
                       r  = {$random(seed)} % 16;
                       op = (r < 5)   ? UMI_REQ_READ :
                            (r < 10)  ? UMI_REQ_WRITE :
                            (r < 13)  ? UMI_REQ_POSTED :
                            (r == 13) ? UMI_REQ_ATOMIC :
                            (r == 14) ? UMI_REQ_RDMA :
                                        UMI_RESP_READ;
                       // mostly sizes that fit, sometimes any
                       if (({$random(seed)} % 8) < 6)
                         sz = {$random(seed)} % ($clog2(DW/8) + 1);
                       else
                         sz = {$random(seed)} % 8;
                       ln = (({$random(seed)} % 4) == 0) ?
                            {$random(seed)} % 8 : 8'd0;
                       // mostly aligned
                       addr = {$random(seed)} % MB;
                       if (({$random(seed)} % 8) != 0)
                         addr = addr & ~((64'd1 << sz) - 1);
                       if (GRPAW != 0)
                         addr[GRPOFFSET+:8] = (({$random(seed)} % 4) == 0) ?
                                              GRPID + 1 : GRPID;
                       // random hostid, eof, eom, prot, qos; EX 1 in 8
                       cmd = ({$random(seed)} & 32'hF8FF_0000) |
                             {16'h0000, ln, sz, op};
                       if (({$random(seed)} % 8) == 0)
                         cmd = cmd | 32'h0100_0000;
                       for (k = 0; k < DW; k = k + 32)
                         data = (data << 32) | {$random(seed)};
                       udev_req_valid   <= 1'b1;
                       udev_req_cmd     <= cmd;
                       udev_req_dstaddr <= addr;
                       udev_req_srcaddr <= {$random(seed), $random(seed)};
                       udev_req_data    <= data;
                    end
                  else
                    udev_req_valid <= 1'b0;
               end
          end
        udev_req_valid  <= 1'b0;
        udev_resp_ready <= 1'b1;
        reg_ready       <= 1'b1;
        repeat (50) @ (posedge clk);
        for (b = 0; b < MB; b = b + 1)
          if (dmem[b] !== mmem[b])
            begin
               errs = errs + 1;
               $display("ERROR: byte %0d is %h, expected %h",
                        b, dmem[b], mmem[b]);
            end
        if (qr != qw)
          begin
             errs = errs + 1;
             $display("ERROR: %0d responses missing", qw - qr);
          end
        $display("RW=%0d DW=%0d SAFE=%0d GRPAW=%0d: %0d requests, %0d responses, %0d errors",
                 RW, DW, SAFE, GRPAW, sent, qr, errs);
        if (errs == 0)
          $display("PASSED");
        else
          $display("FAILED");
        $finish;
     end

   initial
     begin
        #(N * 200);
        $display("ERROR: timeout");
        $display("FAILED");
        $finish;
     end

endmodule
