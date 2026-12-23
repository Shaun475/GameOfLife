// HDMI 640x480 Game of Life (Parametric Resolution + Random Reset Seed)
// Tang Nano 9K (GW1NR-9C) — banked 8-bit BSRAM, update engine on the pixel clock

module HDMI (
    input  wire       sys_clk,      // 27 MHz onboard crystal
    input  wire       sys_rst_n,    // active-low button S1
    output wire [2:0] tmds_d_p,     // HDMI data +  (2=red, 1=green, 0=blue)
    output wire [2:0] tmds_d_n,     // HDMI data -
    output wire       tmds_clk_p,   // HDMI clock +
    output wire       tmds_clk_n    // HDMI clock -
);

    // =========================================================================
    // RESOLUTION SETTING — change ONLY CELL_SCALE (must be a power of 2):
    //   1 -> 640x480 cells (1x1 px)
    //   2 -> 320x240 cells (2x2 px)
    //   4 -> 160x120 cells (4x4 px)
    //   8 ->  80x60  cells (8x8 px)
    // =========================================================================
    localparam CELL_SCALE   = 4;                      // <--- CHANGE THIS
    localparam LIFE_W       = 640 / CELL_SCALE;
    localparam LIFE_H       = 480 / CELL_SCALE;
    localparam LIFE_W_BYTES = LIFE_W / 8;
    localparam DEPTH_BYTES  = LIFE_W_BYTES * LIFE_H;
    localparam DIV_FRAMES   = 4;                      // step every N frames

    // Power-of-2 bit shift for CounterX / CounterY scaling
    localparam SHIFT = (CELL_SCALE == 1) ? 0 :
                       (CELL_SCALE == 2) ? 1 :
                       (CELL_SCALE == 4) ? 2 :
                       (CELL_SCALE == 8) ? 3 : 0;

    // =========================================================================
    // 1) CLOCKING: 27 MHz -> 126 MHz (clk_5x) -> 25.2 MHz (pixclk)
    // =========================================================================
    wire clk_5x;
    wire pixclk;
    wire pll_lock;

    Gowin_rPLL u_pll (
        .clkin  (sys_clk),
        .clkout (clk_5x),    // 126 MHz (5x pixel clock; drives OSER10 only)
        .lock   (pll_lock)
    );

    Gowin_CLKDIV u_div5 (
        .hclkin (clk_5x),
        .resetn (pll_lock),
        .clkout (pixclk)     // 25.2 MHz pixel clock
    );

    wire rst = ~(sys_rst_n & pll_lock);

    // =========================================================================
    // 2) VIDEO TIMING (640x480 @ 60 Hz, totals 800x525)
    // =========================================================================
    reg [9:0] CounterX = 10'd0;
    reg [9:0] CounterY = 10'd0;
    reg hSync_raw, vSync_raw, DrawArea_raw;
    reg hSync, vSync, DrawArea;
    reg [2:0] bit_sel_d = 3'd0;

    wire [9:0] scaled_x = CounterX >> SHIFT;

    always @(posedge pixclk) begin
        if (CounterX == 10'd799) begin
            CounterX <= 10'd0;
            CounterY <= (CounterY == 10'd524) ? 10'd0 : CounterY + 10'd1;
        end else begin
            CounterX <= CounterX + 10'd1;
        end
    end

    always @(posedge pixclk) begin
        DrawArea_raw <= (CounterX < 10'd640) && (CounterY < 10'd480);
        hSync_raw    <= (CounterX >= 10'd656) && (CounterX < 10'd752);
        vSync_raw    <= (CounterY >= 10'd490) && (CounterY < 10'd492);
        bit_sel_d    <= scaled_x[2:0];

        // 1-cycle delay to match synchronous BSRAM read latency
        DrawArea <= DrawArea_raw;
        hSync    <= hSync_raw;
        vSync    <= vSync_raw;
    end

    // Track display row base whenever scaled_y advances (avoids multiplication)
    reg [15:0] disp_row_base = 16'd0;
    reg [9:0]  prev_scaled_y = 10'd0;
    always @(posedge pixclk) begin
        if (CounterX == 10'd799) begin
            if (CounterY == 10'd524) begin
                disp_row_base <= 16'd0;
                prev_scaled_y <= 10'd0;
            end else if (CounterY < 10'd479) begin
                if (((CounterY + 10'd1) >> SHIFT) != prev_scaled_y) begin
                    disp_row_base <= disp_row_base + LIFE_W_BYTES;
                    prev_scaled_y <= (CounterY + 10'd1) >> SHIFT;
                end
            end
        end
    end

    wire [15:0] disp_addr = (CounterX < 10'd640)
                          ? (disp_row_base + {9'd0, scaled_x[9:3]})
                          : disp_row_base;
    wire in_vblank = (CounterY >= 10'd480);

    // =========================================================================
    // 3) DUAL-PORT 8-BIT PACKED BSRAM (explicit 2K x 8 banks)
    // =========================================================================
    reg         life_we;
    reg  [15:0] life_addr;
    reg  [7:0]  life_din;
    wire [7:0]  life_dout;
    wire [7:0]  disp_byte;

    life_bsram_8bit #(
        .DEPTH  (DEPTH_BYTES),
        .ADDR_W (16)
    ) u_fb (
        .clk_a  (pixclk),
        .addr_a (disp_addr),
        .dout_a (disp_byte),

        .clk_b  (pixclk),
        .we_b   (life_we),
        .addr_b (life_addr),
        .din_b  (life_din),
        .dout_b (life_dout)
    );

    wire cell_alive = disp_byte[bit_sel_d];

    // =========================================================================
    // 4) FREE-RUNNING RANDOM GENERATOR (xorshift32, never reset)
    // =========================================================================
    reg  [31:0] rng = 32'h1ACE_B00C;
    wire [31:0] rng1 = rng  ^ (rng  << 13);
    wire [31:0] rng2 = rng1 ^ (rng1 >> 17);
    always @(posedge pixclk) rng <= rng2 ^ (rng2 << 5);

    // =========================================================================
    // 5) GAME OF LIFE UPDATE FSM (on pixclk, starts at VBLANK, 8 cells / 4 cycles)
    //    Takes ~6 ms and stays ahead of the display scan, so no tearing.
    // =========================================================================
    localparam S_INIT  = 3'd0;
    localparam S_IDLE  = 3'd1;
    localparam S_READ  = 3'd2;
    localparam S_WAIT  = 3'd3;
    localparam S_LOAD  = 3'd4;
    localparam S_WRITE = 3'd5;

    reg [2:0]  state     = S_INIT;
    reg [15:0] init_addr = 16'd0;

    // OLD data for the two rows above the row being read
    reg [7:0] row_prev [0:LIFE_W_BYTES-1];
    reg [7:0] row_curr [0:LIFE_W_BYTES-1];

    // bx: 0..LIFE_W_BYTES, by: 0..LIFE_H (the extra one is a dead border)
    reg [6:0]  bx         = 7'd0;
    reg [9:0]  by         = 10'd0;
    reg [15:0] u_row_base = 16'd0;
    reg [3:0]  frame_div  = 4'd0;

    // Saved left-neighbor bits (taken before the line buffers are overwritten)
    reg       top_left = 1'b0, mid_left = 1'b0, bot_left = 1'b0;
    reg [7:0] bot_byte = 8'd0;
    reg [9:0] w_top, w_mid, w_bot;   // {right, 8 target bits, left}

    reg vblank_s1 = 1'b0, vblank_s2 = 1'b0, vblank_d = 1'b0;
    always @(posedge pixclk) begin
        vblank_s1 <= in_vblank;
        vblank_s2 <= vblank_s1;
        vblank_d  <= vblank_s2;
    end
    wire start_vblank = vblank_s2 && ~vblank_d;

    wire [6:0] tx        = bx - 7'd1;                 // column being written
    wire       col_valid = (bx < LIFE_W_BYTES);
    wire [7:0] new_bot   = (col_valid && by < LIFE_H) ? life_dout : 8'd0;

    wire [7:0] next_byte;
    genvar i;
    generate
        for (i = 0; i < 8; i = i + 1) begin : gen_life_byte
            wire [3:0] sum = w_top[i+2] + w_top[i+1] + w_top[i] +
                             w_mid[i+2]              + w_mid[i] +
                             w_bot[i+2] + w_bot[i+1] + w_bot[i];
            assign next_byte[i] = (sum == 4'd3) || (w_mid[i+1] && (sum == 4'd2));
        end
    endgenerate

    always @(posedge pixclk) begin
        if (rst) begin
            state     <= S_INIT;
            init_addr <= 16'd0;
            life_we   <= 1'b0;
            life_addr <= 16'd0;
            life_din  <= 8'd0;
            frame_div <= 4'd0;
        end else begin
            life_we <= 1'b0;

            case (state)
                S_INIT: begin
                    life_we   <= 1'b1;
                    life_addr <= init_addr;
                    life_din  <= rng[7:0] & rng[15:8];   // ~25% alive
                    if (init_addr == DEPTH_BYTES - 1) begin
                        init_addr <= 16'd0;
                        state     <= S_IDLE;
                    end else begin
                        init_addr <= init_addr + 16'd1;
                    end
                end

                S_IDLE: begin
                    if (start_vblank) begin
                        if (frame_div == DIV_FRAMES - 1) begin
                            frame_div  <= 4'd0;
                            bx         <= 7'd0;
                            by         <= 10'd0;
                            u_row_base <= 16'd0;
                            state      <= S_READ;
                        end else begin
                            frame_div <= frame_div + 4'd1;
                        end
                    end
                end

                S_READ: begin
                    life_addr <= u_row_base + {9'd0, bx};
                    state     <= S_WAIT;
                end

                S_WAIT: state <= S_LOAD;

                // Register the 3x10 neighborhood 
                S_LOAD: begin
                    if (bx != 7'd0) begin
                        w_top <= {col_valid ? row_prev[bx][0] : 1'b0, row_prev[tx], top_left};
                        w_mid <= {col_valid ? row_curr[bx][0] : 1'b0, row_curr[tx], mid_left};
                        w_bot <= {new_bot[0], bot_byte, bot_left};

                        top_left <= row_prev[tx][7];
                        mid_left <= row_curr[tx][7];
                        bot_left <= bot_byte[7];

                        row_prev[tx] <= (by == 10'd0) ? 8'd0 : row_curr[tx];
                        row_curr[tx] <= bot_byte;
                    end else begin
                        top_left <= 1'b0;
                        mid_left <= 1'b0;
                        bot_left <= 1'b0;
                    end
                    bot_byte <= new_bot;
                    state    <= S_WRITE;
                end

                S_WRITE: begin
                    if (bx != 7'd0 && by != 10'd0) begin
                        life_we   <= 1'b1;
                        life_addr <= (u_row_base - LIFE_W_BYTES) + {9'd0, tx};
                        life_din  <= next_byte;
                    end

                    state <= S_READ;
                    if (bx == LIFE_W_BYTES) begin
                        bx <= 7'd0;
                        if (by == LIFE_H) begin
                            state <= S_IDLE;
                        end else begin
                            by         <= by + 10'd1;
                            u_row_base <= u_row_base + LIFE_W_BYTES;
                        end
                    end else begin
                        bx <= bx + 7'd1;
                    end
                end

                default: state <= S_IDLE;
            endcase
        end
    end

    // =========================================================================
    // 6) DISPLAY — alive = white, dead = dark gray
    // =========================================================================
    reg [7:0] red, green, blue;

    always @(posedge pixclk) begin
        if (cell_alive) begin
            red   <= 8'hFF;
            green <= 8'hFF;
            blue  <= 8'hFF;
        end else begin
            red   <= 8'h20;
            green <= 8'h20;
            blue  <= 8'h28;
        end
    end

    // =========================================================================
    // 7) TMDS ENCODE
    // =========================================================================
    wire [9:0] TMDS_red, TMDS_green, TMDS_blue;

    TMDS_encoder encode_R (
        .clk (pixclk), .VD (red),   .CD (2'b00),          .VDE (DrawArea), .TMDS (TMDS_red)
    );
    TMDS_encoder encode_G (
        .clk (pixclk), .VD (green), .CD (2'b00),          .VDE (DrawArea), .TMDS (TMDS_green)
    );
    TMDS_encoder encode_B (
        .clk (pixclk), .VD (blue),  .CD ({vSync, hSync}), .VDE (DrawArea), .TMDS (TMDS_blue)
    );

    // =========================================================================
    // 8) SERIALIZE + DIFFERENTIAL OUT
    // =========================================================================
    wire [9:0] TMDS_clk_bits = 10'b0000011111;
    wire ser_r, ser_g, ser_b, ser_c;

    OSER10 #(.GSREN("false"), .LSREN("true")) oser_r (
        .D0(TMDS_red[0]), .D1(TMDS_red[1]), .D2(TMDS_red[2]), .D3(TMDS_red[3]), .D4(TMDS_red[4]),
        .D5(TMDS_red[5]), .D6(TMDS_red[6]), .D7(TMDS_red[7]), .D8(TMDS_red[8]), .D9(TMDS_red[9]),
        .PCLK(pixclk), .FCLK(clk_5x), .RESET(rst), .Q(ser_r)
    );
    OSER10 #(.GSREN("false"), .LSREN("true")) oser_g (
        .D0(TMDS_green[0]), .D1(TMDS_green[1]), .D2(TMDS_green[2]), .D3(TMDS_green[3]), .D4(TMDS_green[4]),
        .D5(TMDS_green[5]), .D6(TMDS_green[6]), .D7(TMDS_green[7]), .D8(TMDS_green[8]), .D9(TMDS_green[9]),
        .PCLK(pixclk), .FCLK(clk_5x), .RESET(rst), .Q(ser_g)
    );
    OSER10 #(.GSREN("false"), .LSREN("true")) oser_b (
        .D0(TMDS_blue[0]), .D1(TMDS_blue[1]), .D2(TMDS_blue[2]), .D3(TMDS_blue[3]), .D4(TMDS_blue[4]),
        .D5(TMDS_blue[5]), .D6(TMDS_blue[6]), .D7(TMDS_blue[7]), .D8(TMDS_blue[8]), .D9(TMDS_blue[9]),
        .PCLK(pixclk), .FCLK(clk_5x), .RESET(rst), .Q(ser_b)
    );
    OSER10 #(.GSREN("false"), .LSREN("true")) oser_c (
        .D0(TMDS_clk_bits[0]), .D1(TMDS_clk_bits[1]), .D2(TMDS_clk_bits[2]), .D3(TMDS_clk_bits[3]), .D4(TMDS_clk_bits[4]),
        .D5(TMDS_clk_bits[5]), .D6(TMDS_clk_bits[6]), .D7(TMDS_clk_bits[7]), .D8(TMDS_clk_bits[8]), .D9(TMDS_clk_bits[9]),
        .PCLK(pixclk), .FCLK(clk_5x), .RESET(rst), .Q(ser_c)
    );

    ELVDS_OBUF obuf_r (.I(ser_r), .O(tmds_d_p[2]), .OB(tmds_d_n[2]));
    ELVDS_OBUF obuf_g (.I(ser_g), .O(tmds_d_p[1]), .OB(tmds_d_n[1]));
    ELVDS_OBUF obuf_b (.I(ser_b), .O(tmds_d_p[0]), .OB(tmds_d_n[0]));
    ELVDS_OBUF obuf_c (.I(ser_c), .O(tmds_clk_p),  .OB(tmds_clk_n));

endmodule


// =============================================================================
// Dual-Port framebuffer built from 2K x 8 BSRAM banks (write-through on port B)
// =============================================================================
module life_bsram_8bit #(
    parameter DEPTH  = 38400,
    parameter ADDR_W = 16
)(
    input  wire              clk_a,
    input  wire [ADDR_W-1:0] addr_a,
    output wire [7:0]        dout_a,
    input  wire              clk_b,
    input  wire              we_b,
    input  wire [ADDR_W-1:0] addr_b,
    input  wire [7:0]        din_b,
    output wire [7:0]        dout_b
);
    // One 2K x 8 block per bank (19 banks for 640x480)
    localparam BANKS = (DEPTH + 2047) / 2048;

    wire [8*BANKS-1:0] qa, qb;
    reg  [4:0] sel_a, sel_b;   // bank select, delayed to match RAM latency

    always @(posedge clk_a) sel_a <= addr_a[15:11];
    always @(posedge clk_b) sel_b <= addr_b[15:11];

    genvar g;
    generate
        for (g = 0; g < BANKS; g = g + 1) begin : bank
            (* syn_ramstyle = "block_ram" *) reg [7:0] mem [0:2047];
            reg [7:0] ra, rb;
            wire we = we_b && (addr_b[15:11] == g);

            always @(posedge clk_a) ra <= mem[addr_a[10:0]];

            always @(posedge clk_b) begin
                if (we) begin
                    mem[addr_b[10:0]] <= din_b;
                    rb <= din_b;
                end else begin
                    rb <= mem[addr_b[10:0]];
                end
            end

            assign qa[8*g +: 8] = ra;
            assign qb[8*g +: 8] = rb;
        end
    endgenerate

    assign dout_a = qa[8*sel_a +: 8];
    assign dout_b = qb[8*sel_b +: 8];
endmodule


// =============================================================================
// TMDS_encoder
// =============================================================================
module TMDS_encoder (
    input            clk,
    input      [7:0] VD,
    input      [1:0] CD,
    input            VDE,
    output reg [9:0] TMDS = 0
);
    wire [3:0] Nb1s = VD[0] + VD[1] + VD[2] + VD[3] + VD[4] + VD[5] + VD[6] + VD[7];
    wire XNOR = (Nb1s > 4'd4) || (Nb1s == 4'd4 && VD[0] == 1'b0);
    wire [8:0] q_m = {~XNOR, q_m[6:0] ^ VD[7:1] ^ {7{XNOR}}, VD[0]};

    reg  [3:0] balance_acc = 0;
    wire [3:0] balance = q_m[0] + q_m[1] + q_m[2] + q_m[3] + q_m[4] + q_m[5] + q_m[6] + q_m[7] - 4'd4;
    wire balance_sign_eq = (balance[3] == balance_acc[3]);
    wire invert_q_m = (balance == 0 || balance_acc == 0) ? ~q_m[8] : balance_sign_eq;
    wire [3:0] balance_acc_inc = balance - ({q_m[8] ^ ~balance_sign_eq} & ~(balance == 0 || balance_acc == 0));
    wire [3:0] balance_acc_new = invert_q_m ? balance_acc - balance_acc_inc : balance_acc + balance_acc_inc;
    wire [9:0] TMDS_data = {invert_q_m, q_m[8], q_m[7:0] ^ {8{invert_q_m}}};
    wire [9:0] TMDS_code = CD[1] ? (CD[0] ? 10'b1010101011 : 10'b0101010100)
                                 : (CD[0] ? 10'b0010101011 : 10'b1101010100);

    always @(posedge clk) TMDS <= VDE ? TMDS_data : TMDS_code;
    always @(posedge clk) balance_acc <= VDE ? balance_acc_new : 4'h0;
endmodule


// =============================================================================
// Gowin rPLL: 27 MHz -> ~126 MHz
// =============================================================================
module Gowin_rPLL (
    output clkout,
    output lock,
    input  clkin
);
    wire clkoutp_o, clkoutd_o, clkoutd3_o, gw_gnd;
    assign gw_gnd = 1'b0;

    rPLL rpll_inst (
        .CLKOUT(clkout), .LOCK(lock),
        .CLKOUTP(clkoutp_o), .CLKOUTD(clkoutd_o), .CLKOUTD3(clkoutd3_o),
        .RESET(gw_gnd), .RESET_P(gw_gnd), .CLKIN(clkin), .CLKFB(gw_gnd),
        .FBDSEL({6{gw_gnd}}), .IDSEL({6{gw_gnd}}), .ODSEL({6{gw_gnd}}),
        .PSDA({4{gw_gnd}}), .DUTYDA({4{gw_gnd}}), .FDLY({4{gw_gnd}})
    );

    defparam rpll_inst.FCLKIN = "27";
    defparam rpll_inst.DYN_IDIV_SEL = "false";
    defparam rpll_inst.IDIV_SEL = 2;
    defparam rpll_inst.DYN_FBDIV_SEL = "false";
    defparam rpll_inst.FBDIV_SEL = 13;
    defparam rpll_inst.DYN_ODIV_SEL = "false";
    defparam rpll_inst.ODIV_SEL = 4;
    defparam rpll_inst.PSDA_SEL = "0000";
    defparam rpll_inst.DYN_DA_EN = "true";
    defparam rpll_inst.DUTYDA_SEL = "1000";
    defparam rpll_inst.CLKOUT_FT_DIR = 1'b1;
    defparam rpll_inst.CLKOUTP_FT_DIR = 1'b1;
    defparam rpll_inst.CLKOUT_DLY_STEP = 0;
    defparam rpll_inst.CLKOUTP_DLY_STEP = 0;
    defparam rpll_inst.CLKFB_SEL = "internal";
    defparam rpll_inst.CLKOUT_BYPASS = "false";
    defparam rpll_inst.CLKOUTP_BYPASS = "false";
    defparam rpll_inst.CLKOUTD_BYPASS = "false";
    defparam rpll_inst.DYN_SDIV_SEL = 2;
    defparam rpll_inst.CLKOUTD_SRC = "CLKOUT";
    defparam rpll_inst.CLKOUTD3_SRC = "CLKOUT";
    defparam rpll_inst.DEVICE = "GW1NR-9C";
endmodule


// =============================================================================
// Gowin CLKDIV /5: clk_5x -> pixclk
// =============================================================================
module Gowin_CLKDIV (
    output clkout,
    input  hclkin,
    input  resetn
);
    wire gw_gnd = 1'b0;

    CLKDIV clkdiv_inst (
        .CLKOUT(clkout),
        .HCLKIN(hclkin),
        .RESETN(resetn),
        .CALIB(gw_gnd)
    );
    defparam clkdiv_inst.DIV_MODE = "5";
    defparam clkdiv_inst.GSREN = "false";
endmodule
