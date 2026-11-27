//-----------------------------
// Flex accelerator testbench
//
// Description:
// Runs all six project workloads, a set of corner cases and optionally
// random sizes in ONE simulation, without resetting the DUT in between.
// The DUT talks to 8 real single_port_memory banks (DataWidth 128).
//
// Per case:
//   1. random int8 A, B / x (same distribution as the baseline)
//   2. golden C / y in int32
//   3. pack the inputs into the flex layout (flex_pkg) and backdoor-load
//      them into the banks; output lines are pre-filled with a garbage
//      pattern so a missed write is always caught
//   4. start -> done, cycles counted exactly like tb_one_mac_gemm
//      (start_and_wait_gemm from includes/test_tasks.svh)
//   5. backdoor-read the banks and compare every output
//   6. log cycles, energy, bytes moved and bank conflicts
//
// Plusargs:
//   +random=N   add N random sizes after the fixed cases
//   +seed=S     seed for the random sizes
//   +cases=N    run only the first N fixed cases (e.g. 6 = project workloads)
//
// Memory layout (lane l of a line = bank l/16, byte l%16; KP = ceil(K/2)):
//   GeMM A : banks 0-1, line mt*KP + kp,   lane 2i+d    = A[16mt+i][2kp+d]
//   GeMM B : banks 2-3, line nt*KP + kp,   lane 32+2j+d = B[2kp+d][16nt+j]
//   GeMM C : banks 4-7, line m*(N/16)+nt,  word w       = C[m][16nt+w]
//   GeMV A : banks 0-7, line +1 per read over (blk, kc, g, kp),
//            lane l = A[256blk+64g+l/2][128kc+2kp+l%2]
//   GeMV x : banks 0-7, line GemvXBase+kc, lane l = x[128kc+l]
//   GeMV y : banks 0-7, line GemvYBase+q,  word w (0..31) = y[32q+w]
//-----------------------------
module tb_flex_accelerator;
  import flex_pkg::*;

  //---------------------------
  // Test cases
  //---------------------------
  typedef struct {
    string       name;
    int unsigned M;
    int unsigned K;
    int unsigned N;
  } test_case_t;

  // The first NumProject cases are the scored workloads
  localparam int unsigned NumProject = 6;

  test_case_t test_cases [$] = '{
    //  name            M     K   N
    '{"GeMM 1",        64,   64, 32},
    '{"GeMM 2",        64,  128, 32},
    '{"GeMM 3",        64,  576, 32},
    '{"GeMV 1",      1536,  576,  1},
    '{"GeMV 2",      3072, 1024,  1},
    '{"GeMV 3",      2816, 2048,  1},
    // Corner cases
    '{"MM oddK",       48,   33, 32},  // odd K, 3x2 tiles
    '{"MM 1tile",      16,    1, 16},  // single tile, K = 1
    '{"MM smallK",     64,    5, 48},  // drain interlock stalls
    '{"MV 1grp",       64,    3,  1},  // single group block
    '{"MV part",      320,  201,  1},  // partial block, odd K, 2 chunks
    '{"MV 3grp",      192,  130,  1},  // 3 groups, short 2nd chunk
    '{"MM again",      32,   64, 16}   // GeMM after GeMV
  };

  // Results per case
  int unsigned case_cycles [$];
  real         case_energy [$];
  int unsigned case_errors [$];
  longint      case_bytes  [$];

  //---------------------------
  // Signals
  //---------------------------
  logic clk_i;
  logic rst_ni;
  logic start;
  logic done;

  logic [SizeWidth-1:0] M_i, K_i, N_i;

  logic [NumBanks-1:0][AddrWidth-1:0] bank_addr;
  logic [NumBanks-1:0]                bank_re;
  logic [NumBanks-1:0]                bank_we;
  line_t                              bank_wdata;
  line_t                              bank_rdata;

  //---------------------------
  // Backdoor image of the banks
  //---------------------------
  // img[b][line] mirrors bank b. Only lines [0, img_lo_n) and
  // [img_hi_base, BankDepth) are copied to and from the banks.
  logic [BankWidth-1:0] img [NumBanks][BankDepth];
  int unsigned img_lo_n;
  localparam int unsigned ImgHiBase = GemvXBase;
  event load_ev, dump_ev;

  //---------------------------
  // Memories: 8 banks of 128 bits
  //---------------------------
  for (genvar b = 0; b < NumBanks; b++) begin : g_bank
    single_port_memory #(
      .DataWidth     ( BankWidth     ),
      .DataDepth     ( BankDepth     ),
      .AddrWidth     ( AddrWidth     )
    ) i_mem (
      .clk_i         ( clk_i         ),
      .rst_ni        ( rst_ni        ),
      .mem_addr_i    ( bank_addr[b]  ),
      .mem_re_i      ( bank_re[b]    ),
      .mem_we_i      ( bank_we[b]    ),
      .mem_wr_data_i ( bank_wdata[b] ),
      .mem_rd_data_o ( bank_rdata[b] )
    );

    // Backdoor copy (constant bank index inside the generate block)
    always @(load_ev) begin
      for (int a = 0; a < img_lo_n; a++)         i_mem.memory[a] = img[b][a];
      for (int a = ImgHiBase; a < BankDepth; a++) i_mem.memory[a] = img[b][a];
    end
    always @(dump_ev) begin
      for (int a = 0; a < img_lo_n; a++)         img[b][a] = i_mem.memory[a];
      for (int a = ImgHiBase; a < BankDepth; a++) img[b][a] = i_mem.memory[a];
    end
  end

  //---------------------------
  // DUT
  //---------------------------
  flex_accelerator_top i_dut (
    .clk_i        ( clk_i      ),
    .rst_ni       ( rst_ni     ),
    .start_i      ( start      ),
    .M_size_i     ( M_i        ),
    .K_size_i     ( K_i        ),
    .N_size_i     ( N_i        ),
    .bank_addr_o  ( bank_addr  ),
    .bank_re_o    ( bank_re    ),
    .bank_we_o    ( bank_we    ),
    .bank_wdata_o ( bank_wdata ),
    .bank_rdata_i ( bank_rdata ),
    .done_o       ( done       )
  );

  //---------------------------
  // Tasks
  //---------------------------
  // test_tasks.svh also declares verify_result_c (unused here), which
  // needs DataDepth; OutDataWidth and AddrWidth come from flex_pkg
  localparam int unsigned DataDepth = BankDepth;
  `include "includes/common_tasks.svh"
  `include "includes/test_tasks.svh"

  //---------------------------
  // Monitors: bytes moved and bank conflicts
  //---------------------------
  longint      bytes_moved;
  int unsigned conflicts;

  always @(posedge clk_i) begin
    if (rst_ni) begin
      bytes_moved += (BankWidth / 8) * ($countones(bank_re) + $countones(bank_we));
      if (|(bank_re & bank_we)) conflicts++;
    end
  end

  //---------------------------
  // Data and packing helpers
  //---------------------------
  byte A[];   // M x K, row major
  byte B[];   // K x N, row major (x for GeMV)
  int  G[];   // M x N golden, row major

  // Byte lane l of a 1024-bit line
  function automatic void put_lane(int unsigned line, int unsigned l, byte v);
    img[l / 16][line][8*(l % 16) +: 8] = v;
  endfunction

  // 32-bit word w of a line, counted from bank first_bank
  function automatic int get_word(int unsigned line, int unsigned first_bank,
                                  int unsigned w);
    return img[first_bank + w / 4][line][32*(w % 4) +: 32];
  endfunction

  function automatic byte a_at(int unsigned m, int unsigned k, int unsigned K);
    return (k < K) ? A[m*K + k] : 8'sd0;  // zero pad odd K
  endfunction

  function automatic void fill_garbage(int unsigned lo_n);
    for (int b = 0; b < NumBanks; b++) begin
      for (int a = 0; a < lo_n; a++)            img[b][a] = {4{32'hDEAD_BEEF}};
      for (int a = ImgHiBase; a < BankDepth; a++) img[b][a] = {4{32'hDEAD_BEEF}};
    end
  endfunction

  task automatic pack_gemm(int unsigned M, int unsigned K, int unsigned N);
    int unsigned KP = (K + 1) / 2;
    int unsigned MT = M / 16, NT = N / 16;
    img_lo_n = (MT*KP > NT*KP) ? MT*KP : NT*KP;
    if (M*NT > img_lo_n) img_lo_n = M*NT;
    fill_garbage(img_lo_n);
    // A on banks 0-1
    for (int mt = 0; mt < MT; mt++)
      for (int kp = 0; kp < KP; kp++)
        for (int i = 0; i < 16; i++)
          for (int d = 0; d < 2; d++)
            put_lane(mt*KP + kp, 2*i + d, a_at(16*mt + i, 2*kp + d, K));
    // B on banks 2-3
    for (int nt = 0; nt < NT; nt++)
      for (int kp = 0; kp < KP; kp++)
        for (int j = 0; j < 16; j++)
          for (int d = 0; d < 2; d++)
            put_lane(nt*KP + kp, 32 + 2*j + d,
                     (2*kp + d < K) ? B[(2*kp + d)*N + 16*nt + j] : 8'sd0);
  endtask

  task automatic pack_gemv(int unsigned M, int unsigned K);
    int unsigned line = 0;
    int unsigned nblk = (M + BlockRows - 1) / BlockRows;
    int unsigned nkc  = (K + ChunkK - 1) / ChunkK;
    img_lo_n = (M * K + 127) / 128 + 2 * nblk * nkc;  // upper bound on A lines
    fill_garbage(img_lo_n);
    // A, in read order
    for (int blk = 0; blk < nblk; blk++) begin
      int unsigned rows   = (M - BlockRows*blk < BlockRows) ? M - BlockRows*blk : BlockRows;
      int unsigned groups = rows / GroupRows;
      for (int kc = 0; kc < nkc; kc++) begin
        int unsigned kn    = (K - ChunkK*kc < ChunkK) ? K - ChunkK*kc : ChunkK;
        int unsigned pairs = (kn + 1) / 2;
        for (int g = 0; g < groups; g++)
          for (int kp = 0; kp < pairs; kp++) begin
            for (int l = 0; l < 128; l++)
              put_lane(line, l, a_at(BlockRows*blk + GroupRows*g + l/2,
                                     ChunkK*kc + 2*kp + l%2, K));
            line++;
          end
      end
    end
    // x
    for (int kc = 0; kc < nkc; kc++)
      for (int l = 0; l < 128; l++)
        put_lane(GemvXBase + kc, l, (ChunkK*kc + l < K) ? B[ChunkK*kc + l] : 8'sd0);
  endtask

  task automatic make_data(int unsigned M, int unsigned K, int unsigned N);
    A = new[M*K];
    B = new[K*N];
    G = new[M*N];
    foreach (A[i]) A[i] = $urandom() % 256;
    foreach (B[i]) B[i] = $urandom() % 256;
    for (int m = 0; m < M; m++)
      for (int n = 0; n < N; n++) begin
        int acc = 0;
        for (int k = 0; k < K; k++) acc += int'(A[m*K + k]) * int'(B[k*N + n]);
        G[m*N + n] = acc;
      end
  endtask

  task automatic check(int unsigned M, int unsigned N, output int unsigned errors);
    errors = 0;
    for (int m = 0; m < M; m++)
      for (int n = 0; n < N; n++) begin
        int got;
        if (N == 1) got = get_word(GemvYBase + m / 32, 0, m % 32);
        else        got = get_word(m*(N/16) + n/16, 4, n % 16);
        if (got !== G[m*N + n]) begin
          if (errors < 10)
            $display("ERROR: C[%0d][%0d] expected %0d (%h), got %0d (%h)",
                     m, n, G[m*N + n], G[m*N + n], got, got);
          errors++;
        end
      end
  endtask

  //---------------------------
  // Clock
  //---------------------------
  initial begin
    clk_i = 1'b0;
    forever #5 clk_i = ~clk_i;
  end

  //---------------------------
  // Sequence driver
  //---------------------------
  initial begin
    int unsigned nrand;
    int unsigned seed;
    int unsigned ncases;

    nrand = 0;
    seed  = 1;
    if ($value$plusargs("random=%d", nrand)) ;
    if ($value$plusargs("seed=%d", seed)) ;
    if ($value$plusargs("cases=%d", ncases))
      while (test_cases.size() > ncases) void'(test_cases.pop_back());
    void'($urandom(seed));
    for (int r = 0; r < nrand; r++) begin
      test_case_t tc;
      if ($urandom() % 2) begin
        tc.name = $sformatf("rMM %0d", r);
        tc.M    = 16 * (1 + $urandom() % 5);
        tc.K    = 1 + $urandom() % 100;
        tc.N    = 16 * (1 + $urandom() % 4);
      end else begin
        tc.name = $sformatf("rMV %0d", r);
        tc.M    = 64 * (1 + $urandom() % 10);
        tc.K    = 1 + $urandom() % 300;
        tc.N    = 1;
      end
      test_cases.push_back(tc);
    end

    start  = 1'b0;
    M_i    = '0;
    K_i    = '0;
    N_i    = '0;
    rst_ni = 1'b0;
    bytes_moved = 0;
    conflicts   = 0;
    #50;
    rst_ni = 1'b1;

    // Only reset once: every case runs back to back on the same DUT
    foreach (test_cases[c]) begin
      int unsigned errs;
      M_i = test_cases[c].M;
      K_i = test_cases[c].K;
      N_i = test_cases[c].N;

      make_data(M_i, K_i, N_i);
      if (N_i == 1) pack_gemv(M_i, K_i);
      else          pack_gemm(M_i, K_i, N_i);
      -> load_ev;
      #1;

      clk_delay(1);
      metrics_pkg::energy = 0;
      bytes_moved         = 0;
      case_cycles.push_back(0);
      start_and_wait_gemm(case_cycles[c]);
      case_energy.push_back(metrics_pkg::energy);
      case_bytes.push_back(bytes_moved);

      -> dump_ev;
      #1;
      check(M_i, N_i, errs);
      case_errors.push_back(errs);

      if (c < NumProject || errs != 0)
        $display("[%0s] M=%0d K=%0d N=%0d: %0s, %0d cycles, %0.0f energy",
                 test_cases[c].name, M_i, K_i, N_i, (errs == 0) ? "PASS" : "FAIL",
                 case_cycles[c], case_energy[c]);
      clk_delay(5);
    end

    print_report();
    $finish;
  end

  //---------------------------
  // Report
  //---------------------------
  function automatic string pad(string str, int unsigned width);
    while (str.len() < width) str = {str, " "};
    return str;
  endfunction

  task automatic print_report();
    int unsigned num_failed = 0;
    real         score      = 0;

    $display("");
    $display("=============================================================================================");
    $display(" RESULTS");
    $display("---------------------------------------------------------------------------------------------");
    $display(" %s | %5s %5s %4s | %8s | %12s | %8s | %6s | %7s | %s",
             pad("Case", 9), "M", "K", "N", "Cycles", "Energy", "Bytes", "MAC/B", "MAC/cyc", "Check");
    $display("---------------------------------------------------------------------------------------------");
    foreach (test_cases[c]) begin
      real macs = real'(test_cases[c].M) * test_cases[c].K * test_cases[c].N;
      if (c < NumProject || c < 13 || case_errors[c] != 0)
        $display(" %s | %5d %5d %4d | %8d | %12.0f | %8d | %6.2f | %7.1f | %s",
                 pad(test_cases[c].name, 9), test_cases[c].M, test_cases[c].K,
                 test_cases[c].N, case_cycles[c], case_energy[c], case_bytes[c],
                 macs / case_bytes[c], macs / case_cycles[c],
                 (case_errors[c] == 0) ? "PASS" : "FAIL");
      if (c < NumProject) score += case_cycles[c] / macs / NumProject;
      if (case_errors[c] != 0) num_failed++;
    end
    $display("---------------------------------------------------------------------------------------------");
    $display(" Score (mean cycles/MAC, project cases): %0.7f", score);
    $display(" Area: %0.0f area units", metrics_pkg::area);
    $display(" Bank read+write conflicts: %0d", conflicts);
    $display("=============================================================================================");
    $display("");

    if (num_failed != 0 || conflicts != 0)
      $fatal(1, "%0d of %0d cases FAILED, %0d conflicts", num_failed, test_cases.size(), conflicts);
    $display("All %0d cases passed!", test_cases.size());
  endtask

endmodule
