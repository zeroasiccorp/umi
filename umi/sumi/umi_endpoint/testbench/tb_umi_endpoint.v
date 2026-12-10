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
 * - Randomized self-checking testbench for umi_endpoint against a byte
 *   model of the memory behind it.
 * - The device behind loc_* follows the endpoint's device contract: one
 *   access per cycle, inside one DW/8-byte bus word (an access that
 *   crosses a bus word is an error), LSB-aligned data, read data the
 *   cycle after the access. It stalls loc_ready at random. Atomics are
 *   swaps (ATYPE 0x08) returning the old value.
 * - Requests: reads of any LEN, SIZE and alignment (SIZE > log2(DW/8)
 *   gets DEVERR), write and posted write packets of at most DW/8 bytes
 *   at any 2^SIZE-aligned address (crossing a bus word or not), atomic
 *   swaps; and requests the endpoint must refuse with DEVERR and no
 *   device access: misaligned reads, writes and atomics, writes and
 *   atomics with 2^SIZE > DW/8, CAS with SIZE = 0. Random request valid and udev_resp_ready. A read is held on
 *   the port until its last access, so the model predicts a request when
 *   it first appears.
 * - Checked: every response packet (cmd, dstaddr, srcaddr, data) against
 *   the split predicted by README 4.1.1 (one RESP_RD per bus word of a
 *   read, LEN per packet, DA advanced, EOM only on the last), in order;
 *   a response held while not taken; every device access inside one bus
 *   word; the memory against the model at the end.
 * - Throughput, with the device always ready and responses always
 *   taken: a stream of single-word reads, one long read, streams of
 *   single-word writes and posted writes, and reads interleaved with
 *   writes each move one bus word per cycle (checked: the requests are
 *   taken in one cycle per bus word, and every response follows within
 *   two cycles of the last).
 * - Prints "PASSED" or "FAILED" and the error count.
 *
 * Run (Icarus, from this directory):
 *   iverilog -g2005 -I ../../include -y ../rtl -y ../../umi_unpack/rtl \
 *            -y ../../umi_pack/rtl -y ../../umi_decode/rtl \
 *            -y ../../umi_exclusive/rtl -o tb.vvp tb_umi_endpoint.v
 *   vvp tb.vvp                       # expect: PASSED
 * Parameters: -P tb_umi_endpoint.DW=128 ... (DW, N, SEED).
 *
 ******************************************************************************/

`timescale 1ns / 1ps

module tb_umi_endpoint;

`include "umi_messages.vh"

   parameter DW   = 64;
   parameter N    = 3000;   // requests
   parameter SEED = 1;

   localparam CW  = 32;
   localparam AW  = 64;
   localparam NB  = DW / 8;
   localparam LNB = $clog2(NB);
   localparam MB  = 8192;   // modelled bytes
   localparam QN  = 1024;   // expected response queue

   reg              clk;
   reg              nreset;
   reg              udev_req_valid;
   reg [CW-1:0]     udev_req_cmd;
   reg [AW-1:0]     udev_req_dstaddr;
   reg [AW-1:0]     udev_req_srcaddr;
   reg [DW-1:0]     udev_req_data;
   reg              udev_resp_ready;
   reg              loc_ready;
   reg [DW-1:0]     loc_rddata;

   wire             udev_req_ready;
   wire             udev_resp_valid;
   wire [CW-1:0]    udev_resp_cmd;
   wire [AW-1:0]    udev_resp_dstaddr;
   wire [AW-1:0]    udev_resp_srcaddr;
   wire [DW-1:0]    udev_resp_data;
   wire [AW-1:0]    loc_addr;
   wire             loc_write;
   wire             loc_read;
   wire             loc_atomic;
   wire [7:0]       loc_opcode;
   wire [2:0]       loc_size;
   wire [7:0]       loc_len;
   wire [7:0]       loc_atype;
   wire [DW-1:0]    loc_wrdata;

   // device memory and reference model
   reg [7:0]        dmem [0:MB-1];
   reg [7:0]        mmem [0:MB-1];

   // expected response packets, in order (circular)
   reg [CW-1:0]     exp_cmd  [0:QN-1];
   reg [AW-1:0]     exp_dst  [0:QN-1];
   reg [AW-1:0]     exp_src  [0:QN-1];
   reg [DW-1:0]     exp_data [0:QN-1];

   integer          qw;
   integer          qr;
   integer          errs;
   integer          sent;
   integer          npkt;
   integer          b;
   integer          k;
   integer          seed;
   integer          r;
   integer          dbytes;
   integer          cyc;
   integer          t0;
   integer          t_acc;
   integer          t_end;
   integer          si;

   // previous-cycle response, for the hold check
   reg              rv_q;
   reg              rr_q;
   reg [CW-1:0]     rc_q;
   reg [AW-1:0]     rdq_q;
   reg [DW-1:0]     rd_q;

   // model scratch
   reg [4:0]        m_op;
   reg [2:0]        m_size;
   reg [7:0]        m_len;
   integer          m_bytes;
   integer          m_off;
   integer          m_n;
   integer          m_a;
   integer          m_end;
   reg [DW-1:0]     m_data;
   reg [CW-1:0]     m_cmd;
   reg              m_seen;   // the request on the port is already modelled
   reg              m_cas;
   reg              m_bad;    // cannot be executed: DEVERR, no access
   integer          m_opsz;

   // stimulus scratch
   reg [4:0]        op;
   reg [2:0]        sz;
   reg [7:0]        ln;
   reg [AW-1:0]     addr;
   reg [CW-1:0]     cmd;
   reg [DW-1:0]     data;
   integer          maxw;

   //######################################
   // DUT
   //######################################

   umi_endpoint #(.CW(CW),
                  .AW(AW),
                  .DW(DW))
   umi_endpoint(.nreset            (nreset),
                .clk               (clk),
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
                .loc_addr          (loc_addr),
                .loc_write         (loc_write),
                .loc_read          (loc_read),
                .loc_atomic        (loc_atomic),
                .loc_opcode        (loc_opcode),
                .loc_size          (loc_size),
                .loc_len           (loc_len),
                .loc_atype         (loc_atype),
                .loc_wrdata        (loc_wrdata),
                .loc_rddata        (loc_rddata),
                .loc_ready         (loc_ready));

   //######################################
   // Device: one access per cycle inside one bus word
   //######################################

   always @ (posedge clk)
     if (nreset & loc_ready & (loc_read | loc_write | loc_atomic))
       begin
          dbytes = (loc_len + 1) << loc_size;
          if ((loc_addr % NB) + dbytes > NB)
            begin
               errs = errs + 1;
               $display("ERROR: access crosses a bus word: addr %h bytes %0d",
                        loc_addr, dbytes);
            end
          if ((loc_read + loc_write + loc_atomic) > 1)
            begin
               errs = errs + 1;
               $display("ERROR: more than one device operation");
            end
          if (loc_read | loc_atomic)
            begin
               loc_rddata <= {DW{1'b0}};
               for (b = 0; b < NB; b = b + 1)
                 if (b < dbytes)
                   loc_rddata[8*b+:8] <= dmem[(loc_addr + b) % MB];
            end
          if (loc_write | loc_atomic)
            for (b = 0; b < NB; b = b + 1)
              if (b < dbytes)
                dmem[(loc_addr + b) % MB] <= loc_wrdata[8*b+:8];
       end

   //######################################
   // Response checks
   //######################################

   // a response not taken is held unchanged
   always @ (posedge clk)
     begin
        if (nreset & rv_q & ~rr_q)
          if (!udev_resp_valid || (udev_resp_cmd != rc_q) ||
              (udev_resp_dstaddr != rdq_q) || (udev_resp_data != rd_q))
            begin
               errs = errs + 1;
               $display("ERROR: response changed while not taken");
            end
        rv_q  <= udev_resp_valid;
        rr_q  <= udev_resp_ready;
        rc_q  <= udev_resp_cmd;
        rdq_q <= udev_resp_dstaddr;
        rd_q  <= udev_resp_data;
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
               if ((udev_resp_cmd !== exp_cmd[qr % QN]) ||
                   (udev_resp_data !== exp_data[qr % QN]) ||
                   (udev_resp_dstaddr !== exp_dst[qr % QN]) ||
                   (udev_resp_srcaddr !== exp_src[qr % QN]))
                 begin
                    errs = errs + 1;
                    $display("ERROR: response %0d cmd %h/%h data %h/%h",
                             qr, udev_resp_cmd, exp_cmd[qr % QN],
                             udev_resp_data, exp_data[qr % QN]);
                    $display("       dstaddr %h/%h srcaddr %h/%h",
                             udev_resp_dstaddr, exp_dst[qr % QN],
                             udev_resp_srcaddr, exp_src[qr % QN]);
                 end
               qr = qr + 1;
            end
       end

   //######################################
   // Reference model, updated when a request first appears (a read is
   // answered before it is taken)
   //######################################

   // queue one expected response packet
   task expect(input [CW-1:0] c, input [AW-1:0] d, input [AW-1:0] s,
               input [DW-1:0] x);
      begin
         exp_cmd[qw % QN]  = c;
         exp_dst[qw % QN]  = d;
         exp_src[qw % QN]  = s;
         exp_data[qw % QN] = x;
         qw = qw + 1;
      end
   endtask

   always @ (posedge clk)
     if (!nreset)
       m_seen = 1'b0;
     else if (udev_req_valid)
       begin
        if (!m_seen)
         begin
          m_seen  = 1'b1;
          m_op    = udev_req_cmd[4:0];
          m_size  = udev_req_cmd[7:5];
          m_len   = udev_req_cmd[15:8];
          m_bytes = (m_len + 1) << m_size;
          m_a     = udev_req_dstaddr;
          // README 3.1, 3.4.6: the address aligned to the operand size
          // (2^SIZE, 2^(SIZE-1) for CAS), CAS SIZE at least 1, and no
          // word wider than the bus
          m_cas   = (m_op == UMI_REQ_ATOMIC) && (m_len == 8'h09);
          m_opsz  = (m_cas && (m_size > 0)) ? m_size - 1 : m_size;
          m_bad   = (m_size > LNB) || ((m_a % (1 << m_opsz)) != 0) ||
                    (m_cas && (m_size == 0));
          if (m_op == UMI_REQ_READ)
            begin
               if (m_bad)
                 begin
                    // DEVERR, no data, one packet
                    m_cmd = udev_req_cmd;
                    m_cmd[4:0]   = UMI_RESP_READ;
                    m_cmd[26:25] = 2'b10;
                    expect(m_cmd, udev_req_srcaddr, udev_req_dstaddr,
                           {DW{1'b0}});
                 end
               else
                 begin
                    // one packet per bus word, README 4.1.1
                    m_off = 0;
                    while (m_off < m_bytes)
                      begin
                         m_end = NB - ((m_a + m_off) % NB);
                         m_n   = (m_bytes - m_off < m_end) ?
                                 (m_bytes - m_off) : m_end;
                         m_data = {DW{1'b0}};
                         for (b = 0; b < NB; b = b + 1)
                           if (b < m_n)
                             m_data[8*b+:8] = mmem[(m_a + m_off + b) % MB];
                         m_cmd = udev_req_cmd;
                         m_cmd[4:0]   = UMI_RESP_READ;
                         m_cmd[15:8]  = (m_n >> m_size) - 1;
                         m_cmd[22]    = udev_req_cmd[22] &
                                        (m_off + m_n == m_bytes);
                         m_cmd[26:25] = 2'b00;
                         expect(m_cmd, udev_req_srcaddr + m_off,
                                udev_req_dstaddr + m_off, m_data);
                         m_off = m_off + m_n;
                      end
                 end
            end
          else if ((m_op == UMI_REQ_WRITE) || (m_op == UMI_REQ_POSTED))
            begin
               if (!m_bad)
                 for (b = 0; b < NB; b = b + 1)
                   if (b < m_bytes)
                     mmem[(m_a + b) % MB] = udev_req_data[8*b+:8];
               if (m_op == UMI_REQ_WRITE)
                 begin
                    m_cmd = udev_req_cmd;
                    m_cmd[4:0]   = UMI_RESP_WRITE;
                    m_cmd[26:25] = m_bad ? 2'b10 : 2'b00;
                    expect(m_cmd, udev_req_srcaddr, udev_req_dstaddr,
                           {DW{1'b0}});
                 end
            end
          else if ((m_op == UMI_REQ_ATOMIC) && m_bad)
            begin
               // DEVERR, no data, the request's fields (ATYPE in LEN)
               m_cmd = udev_req_cmd;
               m_cmd[4:0]   = UMI_RESP_READ;
               m_cmd[26:25] = 2'b10;
               expect(m_cmd, udev_req_srcaddr, udev_req_dstaddr, {DW{1'b0}});
            end
          else if (m_op == UMI_REQ_ATOMIC)
            begin
               // swap of 2^SIZE bytes, old value returned
               m_bytes = 1 << m_size;
               m_data  = {DW{1'b0}};
               for (b = 0; b < NB; b = b + 1)
                 if (b < m_bytes)
                   begin
                      m_data[8*b+:8]       = mmem[(m_a + b) % MB];
                      mmem[(m_a + b) % MB] = udev_req_data[8*b+:8];
                   end
               // one word: LEN 0 in the response (the request carries
               // ATYPE in that field)
               m_cmd = udev_req_cmd;
               m_cmd[4:0]   = UMI_RESP_READ;
               m_cmd[15:8]  = 8'h00;
               m_cmd[26:25] = 2'b00;
               expect(m_cmd, udev_req_srcaddr, udev_req_dstaddr, m_data);
            end
         end
        // the next request on the port is a new one
        if (udev_req_ready)
          m_seen = 1'b0;
       end

   //######################################
   // Stimulus
   //######################################

   initial
     begin
        clk = 1'b0;
        forever #5 clk = ~clk;
     end

   always @ (posedge clk)
     if (!nreset)
       cyc <= 0;
     else
       cyc <= cyc + 1;

   // request si of a throughput stream: kind 0 word reads, 1 word writes,
   // 2 word posted writes, 3 reads and writes alternating, 4 one read of
   // n words
   task stream_req(input integer kind, input integer i, input integer n);
      reg [4:0] o;
      begin
         o = (kind == 0) ? UMI_REQ_READ :
             (kind == 1) ? UMI_REQ_WRITE :
             (kind == 2) ? UMI_REQ_POSTED :
             (kind == 3) ? ((i % 2 == 0) ? UMI_REQ_READ : UMI_REQ_WRITE) :
                           UMI_REQ_READ;
         udev_req_valid   <= 1'b1;
         udev_req_cmd     <= 32'h0040_0000 |
                             {16'h0000, (kind == 4) ? n[7:0] - 8'd1 : 8'd0,
                              LNB[2:0], o};
         udev_req_dstaddr <= 64'h0000_0000_0000_0400 + i * NB;
         udev_req_srcaddr <= 64'h0000_0000_0000_8000 + i * NB;
         for (k = 0; k < DW; k = k + 32)
           data = (data << 32) | {$random(seed)};
         udev_req_data    <= data;
      end
   endtask

   // run a stream; units is the number of bus words moved
   task stream(input [127:0] name, input integer kind, input integer n);
      integer units;
      begin
         units = (kind == 4) ? n : n;
         si = 0;
         @ (posedge clk);
         t0 = cyc;
         stream_req(kind, si, n);
         while (si < ((kind == 4) ? 1 : n))
           begin
              @ (posedge clk);
              if (udev_req_valid & udev_req_ready)
                begin
                   si = si + 1;
                   if (si < ((kind == 4) ? 1 : n))
                     stream_req(kind, si, n);
                   else
                     udev_req_valid <= 1'b0;
                end
           end
         t_acc = cyc;
         while (qr < qw)
           @ (posedge clk);
         t_end = cyc;
         $display("INFO: %0s: %0d bus words taken in %0d cycles, last response %0d cycles later",
                  name, units, t_acc - t0, t_end - t_acc);
         if ((t_acc - t0) != units)
           begin
              errs = errs + 1;
              $display("ERROR: %0s: %0d cycles for %0d bus words", name,
                       t_acc - t0, units);
           end
         if ((t_end - t_acc) > 2)
           begin
              errs = errs + 1;
              $display("ERROR: %0s: responses trail by %0d cycles", name,
                       t_end - t_acc);
           end
      end
   endtask

   initial
     begin
        seed = SEED;
        qw   = 0;
        qr   = 0;
        errs = 0;
        sent = 0;
        rv_q = 1'b0;
        rr_q = 1'b0;
        loc_rddata = {DW{1'b0}};
        for (b = 0; b < MB; b = b + 1)
          begin
             dmem[b] = b;
             mmem[b] = b;
          end
        nreset           = 1'b0;
        udev_req_valid   = 1'b0;
        udev_req_cmd     = {CW{1'b0}};
        udev_req_dstaddr = {AW{1'b0}};
        udev_req_srcaddr = {AW{1'b0}};
        udev_req_data    = {DW{1'b0}};
        udev_resp_ready  = 1'b0;
        loc_ready        = 1'b1;
        repeat (3) @ (posedge clk);
        nreset <= 1'b1;
        repeat (2) @ (posedge clk);
        while (sent < N)
          begin
             @ (posedge clk);
             udev_resp_ready <= ({$random(seed)} % 4) != 0;
             loc_ready       <= ({$random(seed)} % 5) != 0;
             if (!udev_req_valid || udev_req_ready)
               begin
                  if (udev_req_valid & udev_req_ready)
                    sent = sent + 1;
                  // keep the expected queue from overrunning
                  if ((({$random(seed)} % 3) != 0) && (sent < N) &&
                      (qw - qr < QN - 300))
                    begin
                       r = {$random(seed)} % 16;
                       op = (r < 6)   ? UMI_REQ_READ :
                            (r < 11)  ? UMI_REQ_WRITE :
                            (r < 14)  ? UMI_REQ_POSTED :
                                        UMI_REQ_ATOMIC;
                       if (op == UMI_REQ_READ)
                         begin
                            // any size, mostly up to the bus word
                            sz = (({$random(seed)} % 8) == 0) ?
                                 {$random(seed)} % 8 :
                                 {$random(seed)} % (LNB + 1);
                            ln = (({$random(seed)} % 2) == 0) ?
                                 {$random(seed)} % 8 : {$random(seed)} % 256;
                         end
                       else if (op == UMI_REQ_ATOMIC)
                         begin
                            // swap, mostly up to the bus word; a CAS only
                            // with SIZE 0 (refused)
                            sz = (({$random(seed)} % 8) == 0) ?
                                 {$random(seed)} % 8 :
                                 {$random(seed)} % (LNB + 1);
                            ln = 8'h08;
                            if (({$random(seed)} % 8) == 0)
                              begin
                                 sz = 3'd0;
                                 ln = 8'h09;
                              end
                         end
                       else
                         begin
                            // a packet of at most DW/8 bytes; now and then
                            // a word wider than the bus (refused)
                            sz   = {$random(seed)} % (LNB + 1);
                            maxw = NB >> sz;
                            ln   = {$random(seed)} % maxw;
                            if (({$random(seed)} % 16) == 0)
                              begin
                                 sz = {$random(seed)} % 8;
                                 ln = 8'h00;
                              end
                         end
                       // mostly aligned to 2^SIZE, any bus word offset
                       addr = {$random(seed)} % MB;
                       if (({$random(seed)} % 8) != 0)
                         addr = addr & ~((64'd1 << sz) - 1);
                       // random hostid, eof, eom, prot, qos; no EX
                       cmd = ({$random(seed)} & 32'hF8FF_0000) |
                             {16'h0000, ln, sz, op};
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
        loc_ready       <= 1'b1;
        repeat (600) @ (posedge clk);

        // throughput: device always ready, responses always taken
        stream("word reads", 0, 64);
        stream("long read", 4, 64);
        stream("word writes", 1, 64);
        stream("posted writes", 2, 64);
        stream("reads and writes", 3, 64);
        repeat (10) @ (posedge clk);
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
        $display("DW=%0d: %0d requests, %0d response packets, %0d errors",
                 DW, sent, qr, errs);
        if (errs == 0)
          $display("PASSED");
        else
          $display("FAILED");
        $finish;
     end

   initial
     begin
        #200000000;
        $display("ERROR: timeout");
        $display("FAILED");
        $finish;
     end

endmodule
