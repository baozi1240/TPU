module fp16_adder (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        valid_in,
    input  logic [15:0] operand_a,
    input  logic [15:0] operand_b,
    input  logic        subtract,
    output logic [15:0] result,
    output logic        valid_out,
    output logic        overflow,
    output logic        underflow
);

    // FP16格式定义
    localparam SIGN_BIT = 15;        // 修正：符号位是第15位
    localparam EXP_WIDTH = 5;
    localparam MANTISSA_WIDTH = 10;
    localparam EXP_BIAS = 15;
    localparam EXP_MAX = 31;

    // 流水线阶段定义
    typedef struct packed {
        logic        valid;
        logic        subtract;
        logic        sign_a, sign_b;
        logic [4:0]  exp_a, exp_b;
        logic [10:0] mant_a, mant_b;
        logic        zero_a, zero_b;
        logic        inf_a, inf_b;
        logic        nan_a, nan_b;
    } add_stage1_t;

    typedef struct packed {
        logic        valid;
        logic        result_sign;
        logic [5:0]  result_exp;
        logic [12:0] result_mant;
        logic        special_case;
        logic [15:0] special_result;
    } add_stage2_t;

    typedef struct packed {
        logic        valid;
        logic [15:0] result;
        logic        overflow;
        logic        underflow;
    } add_stage3_t;

    // 流水线寄存器
    add_stage1_t add_s1;
    add_stage2_t add_s2;
    add_stage3_t add_s3;

    // 阶段2中使用的临时变量（移到always块外部）
    logic effective_subtract;
    logic inf_sign;
    logic [4:0] exp_diff;
    logic [10:0] mant_large, mant_small;
    logic [12:0] aligned_mant_small;
    logic [12:0] result_mant_temp;
    logic sign_large;
    logic large_is_a;

    // 阶段3中使用的临时变量
    logic [5:0] norm_exp;
    logic [12:0] norm_mant;
    logic [4:0] leading_zeros;
    logic [10:0] rounded_mant;
    logic guard_bit, round_bit, sticky_bit;

    // 阶段1：输入解析和预处理
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            add_s1 <= '0;
        end else begin
            add_s1.valid <= valid_in;
            add_s1.subtract <= subtract;
            
            // 提取各字段
            add_s1.sign_a <= operand_a[SIGN_BIT];
            add_s1.sign_b <= operand_b[SIGN_BIT];
            add_s1.exp_a <= operand_a[14:10];
            add_s1.exp_b <= operand_b[14:10];
            
            // 添加隐含1位
            add_s1.mant_a <= (operand_a[14:10] == 0) ? {1'b0, operand_a[9:0]} : {1'b1, operand_a[9:0]};
            add_s1.mant_b <= (operand_b[14:10] == 0) ? {1'b0, operand_b[9:0]} : {1'b1, operand_b[9:0]};
            
            // 特殊值检测
            add_s1.zero_a <= (operand_a[14:0] == 0);
            add_s1.zero_b <= (operand_b[14:0] == 0);
            add_s1.inf_a <= (operand_a[14:10] == 5'b11111) && (operand_a[9:0] == 0);
            add_s1.inf_b <= (operand_b[14:10] == 5'b11111) && (operand_b[9:0] == 0);
            add_s1.nan_a <= (operand_a[14:10] == 5'b11111) && (operand_a[9:0] != 0);
            add_s1.nan_b <= (operand_b[14:10] == 5'b11111) && (operand_b[9:0] != 0);
        end
    end

    // 阶段2：指数对齐和尾数运算
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            add_s2 <= '0;
        end else begin
            add_s2.valid <= add_s1.valid;
            add_s2.special_case <= 1'b0;
            
            // 处理特殊情况
            if (add_s1.nan_a || add_s1.nan_b) begin
                add_s2.special_case <= 1'b1;
                add_s2.special_result <= 16'h7E00; // NaN
            end else if (add_s1.inf_a || add_s1.inf_b) begin
                add_s2.special_case <= 1'b1;
                if (add_s1.inf_a && add_s1.inf_b) begin
                    effective_subtract = add_s1.subtract ? (add_s1.sign_a == add_s1.sign_b) : (add_s1.sign_a != add_s1.sign_b);
                    if (effective_subtract) begin
                        add_s2.special_result <= 16'h7E00; // NaN (inf - inf)
                    end else begin
                        add_s2.special_result <= {add_s1.sign_a, 15'h7C00}; // inf
                    end
                end else begin
                    inf_sign = add_s1.inf_a ? add_s1.sign_a : (add_s1.sign_b ^ add_s1.subtract);
                    add_s2.special_result <= {inf_sign, 15'h7C00};
                end
            end else if (add_s1.zero_a && add_s1.zero_b) begin
                add_s2.special_case <= 1'b1;
                add_s2.special_result <= {add_s1.sign_a & (add_s1.sign_b ^ add_s1.subtract), 15'b0};
            end else if (add_s1.zero_a) begin
                add_s2.special_case <= 1'b1;
                add_s2.special_result <= {add_s1.sign_b ^ add_s1.subtract, add_s1.exp_b, add_s1.mant_b[9:0]};
            end else if (add_s1.zero_b) begin
                add_s2.special_case <= 1'b1;
                add_s2.special_result <= {add_s1.sign_a, add_s1.exp_a, add_s1.mant_a[9:0]};
            end else begin
                // 正常加减法运算
                effective_subtract = add_s1.subtract ? (add_s1.sign_a == add_s1.sign_b) : (add_s1.sign_a != add_s1.sign_b);
                
                // 选择较大的操作数作为基准
                if (add_s1.exp_a > add_s1.exp_b || 
                   (add_s1.exp_a == add_s1.exp_b && add_s1.mant_a >= add_s1.mant_b)) begin
                    large_is_a = 1'b1;
                    exp_diff = add_s1.exp_a - add_s1.exp_b;
                    mant_large = add_s1.mant_a;
                    mant_small = add_s1.mant_b;
                    add_s2.result_exp = add_s1.exp_a;
                    sign_large = add_s1.sign_a;
                end else begin
                    large_is_a = 1'b0;
                    exp_diff = add_s1.exp_b - add_s1.exp_a;
                    mant_large = add_s1.mant_b;
                    mant_small = add_s1.mant_a;
                    add_s2.result_exp = add_s1.exp_b;
                    sign_large = add_s1.sign_b ^ add_s1.subtract;
                end
                
                // 右移较小尾数进行对齐
                if (exp_diff >= 13) begin
                    aligned_mant_small = 13'b0;
                end else begin
                    aligned_mant_small = {mant_small, 2'b0} >> exp_diff;
                end
                
                // 执行加法或减法
                if (effective_subtract) begin
                    if ({mant_large, 2'b0} >= aligned_mant_small) begin
                        result_mant_temp = {mant_large, 2'b0} - aligned_mant_small;
                        add_s2.result_sign = sign_large;
                    end else begin
                        result_mant_temp = aligned_mant_small - {mant_large, 2'b0};
                        add_s2.result_sign = ~sign_large;
                    end
                end else begin
                    result_mant_temp = {mant_large, 2'b0} + aligned_mant_small;
                    add_s2.result_sign = sign_large;
                end
                
                add_s2.result_mant = result_mant_temp;
            end
        end
    end

    // 阶段3：规格化、舍入和打包
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            add_s3 <= '0;
        end else begin
            add_s3.valid <= add_s2.valid;
            add_s3.overflow <= 1'b0;
            add_s3.underflow <= 1'b0;
            
            if (add_s2.special_case) begin
                add_s3.result <= add_s2.special_result;
            end else if (add_s2.result_mant == 0) begin
                add_s3.result <= {add_s2.result_sign, 15'b0};
            end else begin
                // 规格化
                norm_exp = add_s2.result_exp;
                norm_mant = add_s2.result_mant;
                
                // 检查是否需要左移规格化
                if (norm_mant[12] == 1'b0) begin
                    // 计算前导零
                    leading_zeros = 0;
                    for (int i = 11; i >= 0; i--) begin
                        if (norm_mant[i] == 1'b0) begin
                            leading_zeros = leading_zeros + 1;
                        end else begin
                            break;
                        end
                    end
                    
                    if (leading_zeros < norm_exp) begin
                        norm_mant = norm_mant << leading_zeros;
                        norm_exp = norm_exp - leading_zeros;
                    end else begin
                        // 下溢
                        add_s3.underflow <= 1'b1;
                        add_s3.result <= {add_s2.result_sign, 15'b0};
                    end
                end else if (norm_mant[12]) begin
                    // 需要右移
                    norm_mant = norm_mant >> 1;
                    norm_exp = norm_exp + 1;
                end
                
                // 检查溢出
                if (norm_exp >= EXP_MAX) begin
                    add_s3.overflow <= 1'b1;
                    add_s3.result <= {add_s2.result_sign, 15'h7C00}; // 无穷大
                end else if (norm_exp <= 0) begin
                    add_s3.underflow <= 1'b1;
                    add_s3.result <= {add_s2.result_sign, 15'b0}; // 零
                end else begin
                    // 舍入
                    guard_bit = norm_mant[2];
                    round_bit = norm_mant[1];
                    sticky_bit = norm_mant[0];
                    
                    rounded_mant = norm_mant[12:2];
                    
                    if (guard_bit && (round_bit || sticky_bit || norm_mant[3])) begin
                        rounded_mant = rounded_mant + 1;
                        if (rounded_mant[10]) begin
                            add_s3.result <= {add_s2.result_sign, norm_exp[4:0] + 1, 10'b0};
                        end else begin
                            add_s3.result <= {add_s2.result_sign, norm_exp[4:0], rounded_mant[9:0]};
                        end
                    end else begin
                        add_s3.result <= {add_s2.result_sign, norm_exp[4:0], rounded_mant[9:0]};
                    end
                end
            end
        end
    end

    // 输出赋值
    assign result = add_s3.result;
    assign valid_out = add_s3.valid;
    assign overflow = add_s3.overflow;
    assign underflow = add_s3.underflow;

endmodule