//设计中只要是提到的量（在后面会再次用到的）按照道理都要流水线，这里尤其是sign_a和sign_b

module fp16_adder (
    input  logic [15:0] a,
    input  logic [15:0] b,
    input logic clk,
    input logic rst_n,
    input logic valid_in,
    output logic valid_out,
    output logic overflow,
    output logic underflow,
    output logic [15:0] result
);

    //step1: Extract sign, exponent, and mantissa from inputs
    logic sign_a, sign_b;  
    logic [4:0] exp_a, exp_b;
    logic [10:0] mant_a, mant_b;
    logic a_NaN , bNaN;

    assign sign_a = a[15];
    assign sign_b = b[15];  
    assign exp_a = a[14:10];
    assign exp_b = b[14:10];
    assign mant_a = a[14:10] == 0 ? {1'b0, a[9:0]} : {1'b1, a[9:0]}; // Normalize mantissa or dinormalize mantissa
    assign mant_b = b[14:10] == 0 ? {1'b0, b[9:0]} : {1'b1, b[9:0]}; // Normalize mantissa or dinormalize mantissa
    assign a_NaN = (a[14:10] == 5'b11111);
    assign b_NaN = (b[14:10] == 5'b11111);

    // zero num in a[9:0] or b[9:0]
    logic [3:0] zero_num_a, zero_num_b; // 记录尾数中0的个数,这个是为了后面计算中误差更小一些
    always_comb begin
        if (b[9])           zero_num_b = 0;
        else if (b[8])      zero_num_b = 1;
        else if (b[7])      zero_num_b = 2;
        else if (b[6])      zero_num_b = 3;
        else if (b[5])      zero_num_b = 4;
        else if (b[4])      zero_num_b = 5;
        else if (b[3])      zero_num_b = 6;
        else if (b[2])      zero_num_b = 7;
        else if (b[1])      zero_num_b = 8;
        else                zero_num_b = 9;
    end

    always_comb begin
        if (a[9])           zero_num_a = 0;
        else if (a[8])      zero_num_a = 1;
        else if (a[7])      zero_num_a = 2;
        else if (a[6])      zero_num_a = 3;
        else if (a[5])      zero_num_a = 4;
        else if (a[4])      zero_num_a = 5;
        else if (a[3])      zero_num_a = 6;
        else if (a[2])      zero_num_a = 7;
        else if (a[1])      zero_num_a = 8;
        else                zero_num_a = 9;
    end

    logic [3:0] move_num_a, move_num_b; // 记录尾数需要移动的位数
    assign move_num_a = (exp_a > zero_num_a) ? zero_num_a : exp_a;
    assign move_num_b = (exp_b > zero_num_b) ? zero_num_b : exp_b;

    //step2: Align exponents   组合还是时序好?
    logic [9:0] exp_a_aligned, exp_b_aligned;//这里是为了后面的时序功能
    logic [10:0] mant_a_aligned, mant_b_aligned;//这里是否可以保留更多位数便于舎入
    logic [1:0] reg_a_NaN,reg_b_NaN;
    logic [1:0] reg_sign_a,reg_sign_b;
    always_ff @(posedge clk) begin
        if(!rst_n) begin
            reg_a_NaN <= 2'b0;
            reg_b_NaN <= 2'b0;
            reg_sign_a <= 2'b0;
            reg_sign_b <= 2'b0;
            exp_a_aligned <= 10'b0;
            exp_b_aligned <= 10'b0;
            mant_a_aligned <= 11'b0;
            mant_b_aligned <= 11'b0;
        end else if(valid_in) begin
            reg_a_NaN[0] <= a_NaN;
            reg_b_NaN[0] <= b_NaN;
            reg_sign_a[0] <= sign_a;
            reg_sign_b[0] <= sign_b;
            if(!a_NaN && !b_NaN) begin
                if(exp_a -move_num_a > exp_b - move_num_b) begin
                    exp_a_aligned[4:0] <= exp_a - move_num_a;
                    exp_b_aligned[4:0] <= exp_a - move_num_a;
                    mant_a_aligned[10:0] <= mant_a << move_num_a;
                    mant_b_aligned[10:0] <= mant_b << (exp_b - exp_a + move_num_a );
                end else begin
                    exp_a_aligned[4:0] <= exp_b - move_num_b;
                    exp_b_aligned[4:0] <= exp_b - move_num_b;
                    mant_a_aligned[10:0] <= mant_a << (exp_a - exp_b + move_num_b);
                    mant_b_aligned[10:0] <= mant_b << move_num_b;
                end
            end
        end
    end


    //*****************************************************************

    //compare and b assume a is the max  ，便于最后的符号判断或者溢出判断
    //这里既有组合逻辑也有时序逻辑赋值会不会有问题啊

    logic[10:0] a_temp, b_temp;
    logic a_sign_temp, b_sign_temp;
    always_comb begin
        if (mant_a_aligned[10:0] < mant_b_aligned[10:0])  begin
            a_temp = mant_b_aligned[10:0];
            b_temp = mant_a_aligned[10:0];
            a_sign_temp = reg_sign_b[0];
            b_sign_temp = reg_sign_a[0];
        end else begin
            a_temp = mant_a_aligned[10:0];
            b_temp = mant_b_aligned[10:0];
            a_sign_temp = reg_sign_a[0];
            b_sign_temp = reg_sign_b[0];
        end
    end


    //step3: Add or subtract mantissas based on sign
    logic [11:0] mant_sum;
    always_ff @(posedge clk) begin
        if(!rst_n) begin
            mant_sum <= 0;
        end else begin
            if (a_sign_temp == b_sign_temp) begin
                mant_sum <= a_temp + b_temp;
            end else begin
                mant_sum <= a_temp - b_temp;
            end
            reg_a_NaN[1] <= reg_a_NaN[0];
            reg_b_NaN[1] <= reg_b_NaN[0];
            reg_sign_a[1] <= a_sign_temp;
            reg_sign_b[1] <= b_sign_temp;
            exp_a_aligned[9:5] <= exp_a_aligned[4:0];
            exp_b_aligned[9:5] <= exp_b_aligned[4:0];
        end
    end

    //********************************************************

    logic [3:0] mant_sum_zeronum;
    always_comb begin
        if (mant_sum[11])           mant_sum_zeronum = 0;
        else if (mant_sum[10])      mant_sum_zeronum = 1;
        else if (mant_sum[9])      mant_sum_zeronum = 2;
        else if (mant_sum[8])      mant_sum_zeronum = 3;
        else if (mant_sum[7])      mant_sum_zeronum = 4;
        else if (mant_sum[6])      mant_sum_zeronum = 5;
        else if (mant_sum[5])      mant_sum_zeronum = 6;
        else if (mant_sum[4])      mant_sum_zeronum = 7;
        else if (mant_sum[3])      mant_sum_zeronum = 8;
        else if (mant_sum[2])      mant_sum_zeronum = 9;
        else if (mant_sum[1])      mant_sum_zeronum = 10;
        else                       mant_sum_zeronum = 11;
    end

    logic[4:0] exp_a_final;
    logic[10:0] mant_sum_zeronum_shifted;
    assign exp_a_final = (exp_a_aligned + 5'b1 > mant_sum_zeronum) ? (exp_a_aligned + 5'b1 - mant_sum_zeronum):0;
    assign mant_sum_zeronum_shifted = mant_sum << mant_sum_zeronum;
    always_ff@(posedge clk) begin
        if(!rst_n) begin
            result <= 0;
            overflow <= 0;
            underflow <= 0;
        end else begin
            if(exp_a_final == 31 || reg_a_NaN[1] || reg_b_NaN[1]) begin
                result <= {reg_sign_a[1], 5'b11111, 10'b0}; // NaN
                overflow <= 1;
                underflow <= 0;
            end else if(exp_a_final == 0) begin
                result <= {reg_sign_a[1], 5'b0, mant_sum_zeronum_shifted[11:2]}; // Zero
                overflow <= 0;
                if(mant_sum_zeronum_shifted[11:2] == 0) begin
                    underflow <= 1;
                end else begin
                    underflow <= 0;
                end
            end else begin
                result <= {reg_sign_a[1], exp_a_final, mant_sum_zeronum_shifted[10:1]};
                overflow <= 0;
                underflow <= 0;
            end
        end
    end


//下面是valid_out的逻辑
    logic [1:0] counter;
    always_ff @(posedge clk) begin
        if(!rst_n) begin
            counter <= 0;
            valid_out <= 0;
        end else if(valid_in) begin
            counter[0] <= 1;
        end
        counter[1] <= counter[0];
        valid_out <= counter[1];
    end

    
endmodule