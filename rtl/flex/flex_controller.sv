//-----------------------------
// Flex controller
//
// Description:
// One FSM that runs both GeMM (N > 1) and GeMV (N == 1) on the flex
// datapath. It generates the per-bank SRAM address / read / write
// enables and a "token" of datapath control that travels one cycle
// behind the read, so it reaches the PEs together with the read data
// (the SRAM has a one cycle read latency).
//
// Timing (one cycle SRAM read latency):
// - cycle t   : FSM issues bank addresses + control token (tok_d)
// - cycle t+1 : read data and token (tok_q) reach the PEs,
//               accumulators update at the end of this cycle
// - cycle t+2 : accumulators hold the result; for GeMM the tile whose
//               last k was read at t is copied into the shadows
//               (capture_q)
//
// GeMM loop nest (M, N multiples of 16, any K):
//   for nt in 0..N/16-1                 (column panel)
//    for mt in 0..M/16-1                (row panel)
//     for kp in 0..ceil(K/2)-1          (one A+B line per cycle)
//       16 x 16 x 2 MACs in parallel
//   A line = mt*KP + kp (banks 0-1), B line = nt*KP + kp (banks 2-3)
//   A finished tile is copied to the shadow registers and drained to
//   banks 4-7 (one C row per cycle) while the next tile computes.
//
// GeMV loop nest (M multiple of 64, any K):
//   for blk in 0..ceil(M/256)-1         (256 y rows)
//    for kc in 0..ceil(K/128)-1         (read one 128 B x line)
//     for g in 0..groups-1              (64 y rows each)
//      for kp in 0..pairs-1             (one 128 B A line per cycle)
//   then write the block's y values (2 PE rows = 32 words per line).
//
// States:
//   Idle      : wait for start, latch sizes
//   GemmRun   : read A + B lines (banks 0-3)
//   GemmFlush : wait for the last capture + drain
//   GemvX     : read one x line (banks 0-7)
//   GemvA     : read A lines (banks 0-7)
//   GemvWait  : one bubble, only for blocks with a single group
//   GemvY     : write y lines (banks 0-7)
//-----------------------------
module flex_controller
  import flex_pkg::*;
(
  input  logic                               clk_i,
  input  logic                               rst_ni,
  input  logic                               start_i,
  input  logic [SizeWidth-1:0]               M_size_i,
  input  logic [SizeWidth-1:0]               K_size_i,
  input  logic [SizeWidth-1:0]               N_size_i,
  // SRAM bank control
  output logic [NumBanks-1:0][AddrWidth-1:0] bank_addr_o,
  output logic [NumBanks-1:0]                bank_re_o,
  output logic [NumBanks-1:0]                bank_we_o,
  // Datapath control (aligned with the bank read data)
  output logic                               gemv_o,
  output logic                               pe_valid_o,
  output logic                               pe_init_o,
  output logic [1:0]                         pe_group_o,
  output logic [5:0]                         x_idx_o,
  output logic                               x_load_o,
  // Datapath control for the write side
  output logic                               shadow_capture_o,
  output logic [3:0]                         c_row_o,
  output logic [2:0]                         y_pair_o,
  // Status
  output logic                               busy_o,
  output logic                               done_o
);

  //---------------------------
  // Types
  //---------------------------
  typedef enum logic [2:0] {
    Idle, GemmRun, GemmFlush, GemvX, GemvA, GemvWait, GemvY
  } state_t;

  // Control token: issued with a read, used one cycle later
  typedef struct packed {
    logic                 valid;   // read data holds PE operands
    logic                 init;    // first k: load product, do not add
    logic                 last_k;  // GeMM: last k of a tile (only ever set together
                                   // with valid, so last_k alone means valid && last_k)
    logic [1:0]           group;   // GeMV: group that owns the data
    logic [5:0]           xidx;    // GeMV: x pair to broadcast
    logic                 xload;   // GeMV: read data is an x line
    logic [AddrWidth-1:0] cbase;   // GeMM: first C line of the tile
  } tok_t;

  //---------------------------
  // Registers
  //---------------------------
  state_t state_q, state_d;
  logic   gemv_q, gemv_d;

  // Latched sizes and derived loop bounds
  logic [SizeWidth-1:0] K_q, K_d;
  logic [SizeWidth-1:0] KP_q, KP_d;   // ceil(K/2): k pairs
  logic [SizeWidth-1:0] MT_q, MT_d;   // M/16: row panels
  logic [SizeWidth-1:0] NT_q, NT_d;   // N/16: column panels

  // GeMM counters
  logic [SizeWidth-1:0] kp_q, kp_d;
  logic [SizeWidth-1:0] mt_q, mt_d;
  logic [SizeWidth-1:0] nt_q, nt_d;
  logic [AddrWidth-1:0] a_addr_q, a_addr_d;  // also the GeMV A address
  logic [AddrWidth-1:0] b_base_q, b_base_d;  // nt * KP
  logic [AddrWidth-1:0] cb_q, cb_d;          // 16*mt*NT + nt

  // GeMM drain engine (shadow rows -> banks 4-7)
  logic [4:0]           drain_left_q, drain_left_d;
  logic [AddrWidth-1:0] drain_addr_q, drain_addr_d;
  logic [3:0]           drain_row_q,  drain_row_d;
  logic                 capture_q;
  logic [AddrWidth-1:0] cap_base_q;

  // GeMV counters
  logic [SizeWidth-1:0] m_left_q, m_left_d;  // y rows left incl. this block
  logic [SizeWidth-1:0] k_left_q, k_left_d;  // k left from this chunk on
  logic [AddrWidth-1:0] kc_q, kc_d;          // x chunk index
  logic [1:0]           g_q, g_d;            // group
  logic [AddrWidth-1:0] y_addr_q, y_addr_d;  // y line counter
  logic [2:0]           q_q, q_d;            // y line within the block

  // Token pipeline
  tok_t tok_d, tok_q;

  //---------------------------
  // GeMV per-block / per-chunk bounds (no dividers needed)
  //---------------------------
  // groups in this block: 4, or fewer in the last block
  logic [2:0] gemv_groups;
  // k pairs in this chunk: 64, or fewer in the last chunk
  logic [6:0] gemv_pairs;

  assign gemv_groups = (m_left_q >= BlockRows) ? 3'd4 : {1'b0, m_left_q[7:6]};
  assign gemv_pairs  = (k_left_q >= ChunkK)    ? 7'd64
                                               : 7'((k_left_q + 1) >> 1);

  // GeMM: a tile's last read waits until the drain engine can take the
  // tile 2 cycles later (it only ever stalls for K < 32)
  logic gemm_last_kp;
  logic gemm_can_issue;
  assign gemm_last_kp   = (kp_q == KP_q - 1);
  assign gemm_can_issue = !gemm_last_kp ||
                          ((drain_left_q <= 3) && !tok_q.last_k && !capture_q);

  //---------------------------
  // Next-state logic
  //---------------------------
  always_comb begin
    // Hold everything by default
    state_d      = state_q;
    gemv_d       = gemv_q;
    K_d          = K_q;
    KP_d         = KP_q;
    MT_d         = MT_q;
    NT_d         = NT_q;
    kp_d         = kp_q;
    mt_d         = mt_q;
    nt_d         = nt_q;
    a_addr_d     = a_addr_q;
    b_base_d     = b_base_q;
    cb_d         = cb_q;
    drain_left_d = drain_left_q;
    drain_addr_d = drain_addr_q;
    drain_row_d  = drain_row_q;
    m_left_d     = m_left_q;
    k_left_d     = k_left_q;
    kc_d         = kc_q;
    g_d          = g_q;
    y_addr_d     = y_addr_q;
    q_d          = q_q;

    tok_d        = '0;
    bank_addr_o  = '0;
    bank_re_o    = '0;
    bank_we_o    = '0;
    done_o       = 1'b0;

    //-------------------------
    // GeMM drain engine: runs next to the FSM on banks 4-7.
    // Writes one shadow row per cycle. A capture (re)loads it; the
    // interlock above guarantees at most the very last row of the
    // previous tile is still being written in the capture cycle
    // (it reads the shadows before they are overwritten).
    //-------------------------
    if (drain_left_q != 0) begin
      for (int b = 4; b < 8; b++) begin
        bank_we_o[b]   = 1'b1;
        bank_addr_o[b] = drain_addr_q;
      end
      drain_left_d = drain_left_q - 1;
      drain_addr_d = drain_addr_q + NT_q;
      drain_row_d  = drain_row_q + 1;
    end
    if (capture_q) begin
      drain_left_d = 5'd16;
      drain_addr_d = cap_base_q;
      drain_row_d  = '0;
    end

    case (state_q)
      //-----------------------
      Idle: begin
        if (start_i) begin
          gemv_d   = (N_size_i == 1);
          K_d      = K_size_i;
          KP_d     = (K_size_i + 1) >> 1;
          MT_d     = M_size_i >> 4;
          NT_d     = N_size_i >> 4;
          kp_d     = '0;
          mt_d     = '0;
          nt_d     = '0;
          a_addr_d = '0;
          b_base_d = '0;
          cb_d     = '0;
          m_left_d = M_size_i;
          k_left_d = K_size_i;
          kc_d     = '0;
          g_d      = '0;
          y_addr_d = '0;
          q_d      = '0;
          state_d  = (N_size_i == 1) ? GemvX : GemmRun;
        end
      end

      //-----------------------
      GemmRun: begin
        if (gemm_can_issue) begin
          // A on banks 0-1, B on banks 2-3
          for (int b = 0; b < 2; b++) begin
            bank_re_o[b]   = 1'b1;
            bank_addr_o[b] = a_addr_q;
          end
          for (int b = 2; b < 4; b++) begin
            bank_re_o[b]   = 1'b1;
            bank_addr_o[b] = b_base_q + kp_q;
          end
          tok_d.valid  = 1'b1;
          tok_d.init   = (kp_q == 0);
          tok_d.last_k = gemm_last_kp;
          tok_d.cbase  = cb_q;

          a_addr_d = a_addr_q + 1;
          if (gemm_last_kp) begin
            kp_d = '0;
            if (mt_q == MT_q - 1) begin
              // next column panel: A restarts, B moves on
              mt_d     = '0;
              a_addr_d = '0;
              if (nt_q == NT_q - 1) begin
                state_d = GemmFlush;
              end else begin
                nt_d     = nt_q + 1;
                b_base_d = b_base_q + KP_q;
                cb_d     = nt_q + 1;
              end
            end else begin
              mt_d = mt_q + 1;
              cb_d = cb_q + (NT_q << 4);
            end
          end else begin
            kp_d = kp_q + 1;
          end
        end
      end

      //-----------------------
      GemmFlush: begin
        // Done in the cycle the last row of the last tile is written
        if ((drain_left_q == 1) && !tok_q.last_k && !capture_q) begin
          done_o  = 1'b1;
          state_d = Idle;
        end
      end

      //-----------------------
      GemvX: begin
        for (int b = 0; b < NumBanks; b++) begin
          bank_re_o[b]   = 1'b1;
          bank_addr_o[b] = GemvXBase + kc_q;
        end
        tok_d.xload = 1'b1;
        state_d     = GemvA;
      end

      //-----------------------
      GemvA: begin
        for (int b = 0; b < NumBanks; b++) begin
          bank_re_o[b]   = 1'b1;
          bank_addr_o[b] = a_addr_q;
        end
        tok_d.valid = 1'b1;
        tok_d.init  = (kc_q == 0) && (kp_q == 0);
        tok_d.group = g_q;
        tok_d.xidx  = kp_q[5:0];

        a_addr_d = a_addr_q + 1;
        if (kp_q == SizeWidth'(gemv_pairs - 1)) begin
          kp_d = '0;
          if ({1'b0, g_q} == gemv_groups - 1) begin
            g_d = '0;
            if (k_left_q <= ChunkK) begin
              // block done: write y (needs a bubble if only 1 group,
              // because that group is still accumulating next cycle)
              q_d     = '0;
              state_d = (gemv_groups == 1) ? GemvWait : GemvY;
            end else begin
              k_left_d = k_left_q - ChunkK;
              kc_d     = kc_q + 1;
              state_d  = GemvX;
            end
          end else begin
            g_d = g_q + 1;
          end
        end else begin
          kp_d = kp_q + 1;
        end
      end

      //-----------------------
      GemvWait: begin
        state_d = GemvY;
      end

      //-----------------------
      GemvY: begin
        for (int b = 0; b < NumBanks; b++) begin
          bank_we_o[b]   = 1'b1;
          bank_addr_o[b] = GemvYBase + y_addr_q;
        end
        y_addr_d = y_addr_q + 1;
        q_d      = q_q + 1;
        if ({1'b0, q_q} == {gemv_groups, 1'b0} - 1) begin
          if (m_left_q <= BlockRows) begin
            done_o  = 1'b1;
            state_d = Idle;
          end else begin
            m_left_d = m_left_q - BlockRows;
            k_left_d = K_q;
            kc_d     = '0;
            state_d  = GemvX;
          end
        end
      end

      default: state_d = Idle;
    endcase
  end

  //---------------------------
  // Registers
  //---------------------------
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q      <= Idle;
      gemv_q       <= 1'b0;
      K_q          <= '0;
      KP_q         <= '0;
      MT_q         <= '0;
      NT_q         <= '0;
      kp_q         <= '0;
      mt_q         <= '0;
      nt_q         <= '0;
      a_addr_q     <= '0;
      b_base_q     <= '0;
      cb_q         <= '0;
      drain_left_q <= '0;
      drain_addr_q <= '0;
      drain_row_q  <= '0;
      capture_q    <= 1'b0;
      cap_base_q   <= '0;
      m_left_q     <= '0;
      k_left_q     <= '0;
      kc_q         <= '0;
      g_q          <= '0;
      y_addr_q     <= '0;
      q_q          <= '0;
      tok_q        <= '0;
    end else begin
      state_q      <= state_d;
      gemv_q       <= gemv_d;
      K_q          <= K_d;
      KP_q         <= KP_d;
      MT_q         <= MT_d;
      NT_q         <= NT_d;
      kp_q         <= kp_d;
      mt_q         <= mt_d;
      nt_q         <= nt_d;
      a_addr_q     <= a_addr_d;
      b_base_q     <= b_base_d;
      cb_q         <= cb_d;
      drain_left_q <= drain_left_d;
      drain_addr_q <= drain_addr_d;
      drain_row_q  <= drain_row_d;
      // the tile whose last k is at the PEs now is final next cycle
      capture_q    <= tok_q.last_k;
      cap_base_q   <= tok_q.cbase;
      m_left_q     <= m_left_d;
      k_left_q     <= k_left_d;
      kc_q         <= kc_d;
      g_q          <= g_d;
      y_addr_q     <= y_addr_d;
      q_q          <= q_d;
      tok_q        <= tok_d;
    end
  end

  //---------------------------
  // Outputs
  //---------------------------
  assign gemv_o           = gemv_q;
  assign pe_valid_o       = tok_q.valid;
  assign pe_init_o        = tok_q.init;
  assign pe_group_o       = tok_q.group;
  assign x_idx_o          = tok_q.xidx;
  assign x_load_o         = tok_q.xload;
  assign shadow_capture_o = capture_q;
  assign c_row_o          = drain_row_q;
  assign y_pair_o         = q_q;
  assign busy_o           = (state_q != Idle);

  //---------------------------
  // Simulation checks
  //---------------------------
  // synthesis translate_off
  always @(posedge clk_i) begin
    if (rst_ni && (state_q == Idle) && start_i) begin
      if (N_size_i == 1) begin
        if ((M_size_i == 0) || (M_size_i % GroupRows != 0) || (K_size_i == 0))
          $error("%m: GeMV needs M a multiple of %0d and K > 0 (M=%0d K=%0d)",
                 GroupRows, M_size_i, K_size_i);
        // Address map: A lines [0, GemvXBase), x lines [GemvXBase, GemvYBase),
        // y lines [GemvYBase, BankDepth). A uses (M/64) * ceil(K/2) lines.
        if ((int'(M_size_i) / GroupRows) * ((int'(K_size_i) + 1) / 2) > int'(GemvXBase))
          $error("%m: GeMV A (M=%0d K=%0d) does not fit below the x lines at %0h",
                 M_size_i, K_size_i, GemvXBase);
        if ((int'(K_size_i) + ChunkK - 1) / ChunkK > int'(GemvYBase) - int'(GemvXBase))
          $error("%m: GeMV x (K=%0d) does not fit below the y lines at %0h",
                 K_size_i, GemvYBase);
        if ((int'(M_size_i) + 31) / 32 > int'(BankDepth) - int'(GemvYBase))
          $error("%m: GeMV y (M=%0d) does not fit in the banks", M_size_i);
      end else begin
        if ((M_size_i == 0) || (N_size_i == 0) || (M_size_i % ArrRows != 0) ||
            (N_size_i % ArrCols != 0) || (K_size_i == 0))
          $error("%m: GeMM needs M, N multiples of 16 and K > 0 (M=%0d K=%0d N=%0d)",
                 M_size_i, K_size_i, N_size_i);
      end
    end
    if (rst_ni && capture_q && (drain_left_q > 1))
      $error("%m: capture while %0d shadow rows were not drained", drain_left_q);
    if (rst_ni && |(bank_re_o & bank_we_o))
      $error("%m: a bank reads and writes in the same cycle");
  end
  // synthesis translate_on

endmodule
