module fp16_fma (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        valid_in,
    input  logic [15:0] operand_a,      // 乘数A
    input  logic [15:0] operand_b,      // 乘数B  
    input  logic [15:0] operand_c,      // 加数C
    input  logic        negate_product, // 1: 计算 C - A*B
    output logic [15:0] result,         // A*B + C 或 C - A*B
    output logic        valid_out,
    output logic        overflow,
    output logic        underflow
);

    // FP16格式定义
    localparam EXP_BIAS = 15;
    localparam EXP_MAX = 31;

    // 流水线寄存器优化设计 - 2级流水线以提高频率
    typedef struct packed {
        logic        valid;
        logic        negate_prod;
        logic        sign_a, sign_b, sign_c;
        logic [4:0]  exp_a, exp_b, exp_c;
        logic [10:0] mant_a, mant_b, mant_c;
        logic [21:0] product;           // A*B的乘积结果
        logic [5:0]  product_exp;       // 乘积的指数
        logic        product_sign;      // 乘积的符号
        logic        special_case;
        logic [15:0] special_result;
    } fma_stage1_t;

    typedef struct packed {
        logic        valid;
        logic [15:0] result;
        logic        overflow;
        logic        underflow;
    } fma_stage2_t;

    fma_stage1_t fma_s1;
    fma_stage2_t fma_s2;

    // 快速前导零检测器
    function automatic logic [4:0] count_leading_zeros(input logic [23:0] value);
        logic [4:0] count;
        count = 0;
        for (int i = 23; i >= 0; i--) begin
            if (value[i] == 1'b0) count = count + 1;
            else break;
        end
        return count;
    endfunction

    // 阶段1：乘法运算和预对齐
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            fma_s1 <= '0;
        end else begin
            fma_s1.valid <= valid_in;
            fma_s1.negate_prod <= negate_product;
            fma_s1.special_case <= 1'b0;
            
            // 解析输入
            fma_s1.sign_a <= operand_a[15];
            fma_s1.sign_b <= operand_b[15];  
            fma_s1.sign_c <= operand_c[15];
            fma_s1.exp_a <= operand_a[14:10];
            fma_s1.exp_b <= operand_b[14:10];
            fma_s1.exp_c <= operand_c[14:10];
            
            // 尾数处理（包含隐含1位）
            fma_s1.mant_a <= (operand_a[14:10] == 0) ? {1'b0, operand_a[9:0]} : {1'b1, operand_a[9:0]};
            fma_s1.mant_b <= (operand_b[14:10] == 0) ? {1'b0, operand_b[9:0]} : {1'b1, operand_b[9:0]};
            fma_s1.mant_c <= (operand_c[14:10] == 0) ? {1'b0, operand_c[9:0]} : {1'b1, operand_c[9:0]};
            
            // 特殊情况检测
            logic zero_a = (operand_a[14:0] == 0);
            logic zero_b = (operand_b[14:0] == 0);
            logic zero_c = (operand_c[14:0] == 0);
            logic inf_a = (operand_a[14:10] == 5'b11111) && (operand_a[9:0] == 0);
            logic inf_b = (operand_b[14:10] == 5'b11111) && (operand_b[9:0] == 0);
            logic inf_c = (operand_c[14:10] == 5'b11111) && (operand_c[9:0] == 0);
            logic nan_a = (operand_a[14:10] == 5'b11111) && (operand_a[9:0] != 0);
            logic nan_b = (operand_b[14:10] == 5'b11111) && (operand_b[9:0] != 0);
            logic nan_c = (operand_c[14:10] == 5'b11111) && (operand_c[9:0] != 0);
            
            if (nan_a || nan_b || nan_c) begin
                fma_s1.special_case <= 1'b1;
                fma_s1.special_result <= 16'h7E00; // NaN
            end else if ((zero_a || zero_b) && inf_c) begin
                fma_s1.special_case <= 1'b1;
                fma_s1.special_result <= {operand_c[15] ^ negate_product, 15'h7C00};
            end else if (zero_a || zero_b) begin
                fma_s1.special_case <= 1'b1;
                fma_s1.special_result <= negate_product ? {~operand_c[15], operand_c[14:0]} : operand_c;
            end else begin
                // 正常情况：执行乘法
                logic [21:0] mult_result;
                logic [5:0] mult_exp;
                logic mult_sign;
                
                mult_result = fma_s1.mant_a * fma_s1.mant_b;
                mult_exp = fma_s1.exp_a + fma_s1.exp_b - EXP_BIAS;
                mult_sign = fma_s1.sign_a ^ fma_s1.sign_b ^ negate_product;
                
                fma_s1.product <= mult_result;
                fma_s1.product_exp <= mult_exp;
                fma_s1.product_sign <= mult_sign;
            end
        end
    end

    // 阶段2：加法运算和最终结果生成
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            fma_s2 <= '0;
        end else begin
            fma_s2.valid <= fma_s1.valid;
            fma_s2.overflow <= 1'b0;
            fma_s2.underflow <= 1'b0;
            
            if (fma_s1.special_case) begin
                fma_s2.result <= fma_s1.special_result;
            end else begin
                // 执行 (A*B) + C 的加法部分
                logic [5:0] aligned_exp;
                logic [24:0] aligned_product, aligned_c;
                logic [25:0] sum_result;
                logic result_sign;
                logic effective_subtract;
                
                // 指数对齐
                if (fma_s1.product_exp >= fma_s1.exp_c) begin
                    aligned_exp = fma_s1.product_exp;
                    aligned_product = {1'b0, fma_s1.product, 2'b0};
                    if (fma_s1.product_exp - fma_s1.exp_c >= 25) begin
                        aligned_c = 25'b0;
                    end else begin
                        aligned_c = {1'b0, fma_s1.mant_c, 13'b0} >> (fma_s1.product_exp - fma_s1.exp_c);
                    end
                end else begin
                    aligned_exp = fma_s1.exp_c;
                    aligned_c = {1'b0, fma_s1.mant_c, 13'b0};
                    if (fma_s1.exp_c - fma_s1.product_exp >= 25) begin
                        aligned_product = 25'b0;
                    end else begin
                        aligned_product = {1'b0, fma_s1.product, 2'b0} >> (fma_s1.exp_c - fma_s1.product_exp);
                    end
                end
                
                effective_subtract = (fma_s1.product_sign != fma_s1.sign_c);
                
                // 执行加减法
                if (effective_subtract) begin
                    if (aligned_product >= aligned_c) begin
                        sum_result = {1'b0, aligned_product} - {1'b0, aligned_c};
                        result_sign = fma_s1.product_sign;
                    end else begin
                        sum_result = {1'b0, aligned_c} - {1'b0, aligned_product};
                        result_sign = fma_s1.sign_c;
                    end
                end else begin
                    sum_result = {1'b0, aligned_product} + {1'b0, aligned_c};
                    result_sign = fma_s1.product_sign;
                end
                
                // 规格化和舍入
                if (sum_result == 0) begin
                    fma_s2.result <= 16'b0;
                end else begin
                    logic [5:0] final_exp;
                    logic [10:0] final_mantissa;
                    
                    // 计算规格化后的指数和尾数
                    if (sum_result[25]) begin
                        final_exp = aligned_exp + 1;
                        final_mantissa = sum_result[25:15];
                    end else if (sum_result[24]) begin
                        final_exp = aligned_exp;
                        final_mantissa = sum_result[24:14];
                    end else begin
                        // 需要左移规格化
                        logic [4:0] lz_count = count_leading_zeros(sum_result[23:0]);
                        final_exp = aligned_exp - lz_count;
                        final_mantissa = (sum_result[23:0] << lz_count) >> 13;
                    end
                    
                    // 检查溢出和下溢
                    if (final_exp >= EXP_MAX) begin
                        fma_s2.overflow <= 1'b1;
                        fma_s2.result <= {result_sign, 15'h7C00};
                    end else if (final_exp <= 0) begin
                        fma_s2.underflow <= 1'b1;
                        fma_s2.result <= {result_sign, 15'b0};
                    end else begin
                        // 舍入
                        logic [9:0] rounded_mant = final_mantissa[9:0];
                        if (final_mantissa[10] && (|final_mantissa[9:0] || sum_result[13])) begin
                            rounded_mant = rounded_mant + 1;
                        end
                        fma_s2.result <= {result_sign, final_exp[4:0], rounded_mant};
                    end
                end
            end
        end
    end

    assign result = fma_s2.result;
    assign valid_out = fma_s2.valid;
    assign overflow = fma_s2.overflow;
    assign underflow = fma_s2.underflow;

endmodule