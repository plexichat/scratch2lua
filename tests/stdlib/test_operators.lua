local H = dofile("tests/stdlib/harness.lua")
local scratch = H.scratch

local function values(project, seed)
    local snapshot = H.run(project, 1, { seed = seed })
    return H.target(snapshot, "Sprite1", false).variables
end

-- Comparison and coercion table.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = {
                abc_eq = false, empty_zero = false, zero_empty = false,
                spaced = false, case_lt = false, case_gt = false,
                bool_one = false, bool_zero = false,
            },
            scripts = {
                scratch.when_green_flag(function(self)
                    self.vars.abc_eq = scratch.eq("abc", "ABC")
                    self.vars.empty_zero = scratch.eq(0, "")
                    self.vars.zero_empty = scratch.eq("", 0)
                    self.vars.spaced = scratch.eq(" 1", "1")
                    self.vars.case_lt = scratch.lt("a", "B")
                    self.vars.case_gt = scratch.gt("B", "a")
                    self.vars.bool_one = scratch.eq(true, 1)
                    self.vars.bool_zero = scratch.eq(false, 0)
                end),
            },
        } },
    }
    local v = values(project)
    H.eq(v.abc_eq, true, "case-insensitive equality")
    H.eq(v.empty_zero, false, "0 is not empty string")
    H.eq(v.zero_empty, false, "empty string is not 0")
    H.eq(v.spaced, true, "whitespace around number")
    H.eq(v.case_lt, true, "case-insensitive less than")
    H.eq(v.case_gt, true, "case-insensitive greater than")
    H.eq(v.bool_one, true, "true equals 1")
    H.eq(v.bool_zero, true, "false equals 0")
end

-- Numeric casts used by arithmetic.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = {
                hex = 0, exponent = 0, word = 0, empty = 0, truth = 0,
                falsehood = 0, spaced = 0, missing = 0, sum = 0, difference = 0,
                product = 0, quotient = 0, div_inf = false, div_nan = false,
            },
            scripts = {
                scratch.when_green_flag(function(self)
                    self.vars.hex = scratch.add("0x10", 0)
                    self.vars.exponent = scratch.add("1e2", 0)
                    self.vars.word = scratch.add("abc", 0)
                    self.vars.empty = scratch.add("", 0)
                    self.vars.truth = scratch.add(true, 0)
                    self.vars.falsehood = scratch.add(false, 0)
                    self.vars.spaced = scratch.add(" 5 ", 0)
                    self.vars.missing = scratch.add(nil, 0)
                    self.vars.sum = scratch.add("2", 3)
                    self.vars.difference = scratch.sub(2, "3")
                    self.vars.product = scratch.mul("4", 2.5)
                    self.vars.quotient = scratch.div(1, 2)
                    self.vars.div_inf = scratch.div(1, 0) == math.huge
                    local nan = scratch.div(0, 0)
                    self.vars.div_nan = nan ~= nan
                end),
            },
        } },
    }
    local v = values(project)
    H.eq(v.hex, 16, "hex string to number")
    H.eq(v.exponent, 100, "exponent string to number")
    H.eq(v.word, 0, "non-numeric string is 0")
    H.eq(v.empty, 0, "empty string is 0")
    H.eq(v.truth, 1, "true is 1")
    H.eq(v.falsehood, 0, "false is 0")
    H.eq(v.spaced, 5, "spaced number")
    H.eq(v.missing, 0, "nil is 0")
    H.eq(v.sum, 5, "add")
    H.eq(v.difference, -1, "subtract")
    H.eq(v.product, 10, "multiply")
    H.eq(v.quotient, 0.5, "divide")
    H.eq(v.div_inf, true, "division by zero is infinity")
    H.eq(v.div_nan, true, "0/0 is NaN")
end

-- Boolean casts.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = {
                zero = true, false_string = true, false_upper = true,
                empty = true, space = true, number_zero = true, positive = true,
                and_false = true, or_true = true, not_false = true,
            },
            scripts = {
                scratch.when_green_flag(function(self)
                    self.vars.zero = scratch.bool("0")
                    self.vars.false_string = scratch.bool("false")
                    self.vars.false_upper = scratch.bool("FALSE")
                    self.vars.empty = scratch.bool("")
                    self.vars.space = scratch.bool(" ")
                    self.vars.number_zero = scratch.bool(0)
                    self.vars.positive = scratch.bool(3)
                    self.vars.and_false = scratch.and_("0", "hello")
                    self.vars.or_true = scratch.or_("0", "hello")
                    self.vars.not_false = scratch.not_("false")
                end),
            },
        } },
    }
    local v = values(project)
    H.eq(v.zero, false, "string 0 is false")
    H.eq(v.false_string, false, "string false is false")
    H.eq(v.false_upper, false, "uppercase FALSE is false")
    H.eq(v.empty, false, "empty string is false")
    H.eq(v.space, true, "space is true")
    H.eq(v.number_zero, false, "number 0 is false")
    H.eq(v.positive, true, "positive number is true")
    H.eq(v.and_false, false, "and")
    H.eq(v.or_true, true, "or")
    H.eq(v.not_false, true, "not")
end

-- Randomness follows the specified 32-bit LCG exactly.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = { first = 0, same = 0, second = 0 },
            scripts = {
                scratch.when_green_flag(function(self)
                    self.vars.first = scratch.random(1, 10)
                    self.vars.same = scratch.random(5, 5)
                    self.vars.second = scratch.random(1, 10)
                end),
            },
        } },
    }
    local v = values(project, 1)
    H.eq(v.first, 3, "seed 1 first random")
    H.eq(v.same, 5, "equal bounds random")
    H.eq(v.second, 4, "equal bounds does not consume the LCG")
end

do
    local project = H.project {
        sprites = { H.sprite {
            variables = { a = 0, b = 0, c = 0 },
            scripts = {
                scratch.when_green_flag(function(self)
                    self.vars.a = scratch.random(1, 10)
                    self.vars.b = scratch.random(1, 10)
                    self.vars.c = scratch.random(1, 10)
                end),
            },
        } },
    }
    local v = values(project, 0)
    H.eq(v.a, 3, "seed 0 random 1")
    H.eq(v.b, 3, "seed 0 random 2")
    H.eq(v.c, 9, "seed 0 random 3")
end

do
    local project = H.project {
        sprites = { H.sprite {
            variables = { floating = 0, reversed = 0 },
            scripts = {
                scratch.when_green_flag(function(self)
                    self.vars.floating = scratch.random(0.1, 1.0)
                    self.vars.reversed = scratch.random(10, 1)
                end),
            },
        } },
    }
    local v = values(project, 0)
    H.near(v.floating, 0.1 + 0.23606797284446657 * 0.9, 1e-12,
        "float random range")
    H.eq(v.reversed, 3, "reversed integer bounds")
end

-- Math operators and Scratch rounding/modulo.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = {
                mod_one = 0, mod_negative = 0, mod_negative_divisor = 0,
                round_up = 0, round_negative = 0, round_down = 0,
                join_number = 0, join_boolean = 0, join_decimal = 0,
                join_one = "", join_tiny = "", join_millionth = "",
                join_big = "", join_third = "", join_rounding = "",
                eq_dot = false,
                letter = "", letter_zero = "", letter_past = "", letter_round = "",
                letter_string = "", text_length = 0, contains = false,
                contains_case = false, contains_empty = false,
                math_abs = 0, math_floor = 0, math_ceil = 0, math_sqrt = 0,
                math_sin = 0, math_cos = 0, math_asin = 0, math_acos = 0,
                math_atan = 0, math_ln = 0, math_log = 0, math_exp = 0,
                math_pow10 = 0, math_unknown = 0,
                tan_positive = false, tan_negative = false, tan_45 = 0,
                ceil_alias = 0, native_math = 0, native_mod = 0,
            },
            scripts = {
                scratch.when_green_flag(function(self)
                    self.vars.mod_one = scratch.mod(7, 3)
                    self.vars.mod_negative = scratch.mod(-7, 3)
                    self.vars.mod_negative_divisor = scratch.mod(7, -3)
                    self.vars.round_up = scratch.round(2.5)
                    self.vars.round_negative = scratch.round(-2.5)
                    self.vars.round_down = scratch.round(2.4)
                    self.vars.join_number = scratch.join(1, "a")
                    self.vars.join_boolean = scratch.join(true, false)
                    self.vars.join_decimal = scratch.join(1.5, "")
                    self.vars.join_one = scratch.join(1.0, "")
                    self.vars.join_tiny = scratch.join(1e-7, "")
                    self.vars.join_millionth = scratch.join(1e-6, "")
                    self.vars.join_big = scratch.join(1e20, "")
                    self.vars.join_third = scratch.join(1 / 3, "")
                    self.vars.join_rounding = scratch.join(0.1 + 0.2, "")
                    self.vars.eq_dot = scratch.eq("1.", "1")
                    self.vars.letter = scratch.letter_of(1, "abc")
                    self.vars.letter_zero = scratch.letter_of(0, "abc")
                    self.vars.letter_past = scratch.letter_of(4, "abc")
                    self.vars.letter_round = scratch.letter_of(1.9, "abc")
                    self.vars.letter_string = scratch.letter_of("2", "abc")
                    self.vars.text_length = scratch.length("abc")
                    self.vars.contains = scratch.contains("Hello", "ELL")
                    self.vars.contains_case = scratch.contains("Hello", "ell")
                    self.vars.contains_empty = scratch.contains("", "")
                    self.vars.math_abs = scratch.mathop("abs", -5)
                    self.vars.math_floor = scratch.mathop("floor", 2.9)
                    self.vars.math_ceil = scratch.mathop("ceiling", 2.1)
                    self.vars.math_sqrt = scratch.mathop("sqrt", 9)
                    self.vars.math_sin = scratch.mathop("sin", 30)
                    self.vars.math_cos = scratch.mathop("cos", 60)
                    self.vars.math_asin = scratch.mathop("asin", 1)
                    self.vars.math_acos = scratch.mathop("acos", 0)
                    self.vars.math_atan = scratch.mathop("atan", 1)
                    self.vars.math_ln = scratch.mathop("ln", math.exp(1))
                    self.vars.math_log = scratch.mathop("log", 100)
                    self.vars.math_exp = scratch.mathop("e ^", 0)
                    self.vars.math_pow10 = scratch.mathop("10 ^", 2)
                    self.vars.math_unknown = scratch.mathop("nope", 5)
                    self.vars.tan_positive = scratch.mathop("tan", 90) == math.huge
                    self.vars.tan_negative = scratch.mathop("tan", -90) == -math.huge
                    self.vars.tan_45 = scratch.mathop("tan", 45)
                    self.vars.ceil_alias = scratch.ceil(2.1)
                    self.vars.native_math = 2 + 3 * 4
                    self.vars.native_mod = -7 % 3
                end),
            },
        } },
    }
    local v = values(project)
    H.eq(v.mod_one, 1, "mod")
    H.eq(v.mod_negative, 2, "floored mod negative")
    H.eq(v.mod_negative_divisor, -2, "floored mod negative divisor")
    H.eq(v.round_up, 3, "round ties up")
    H.eq(v.round_negative, -2, "round negative tie toward +infinity")
    H.eq(v.round_down, 2, "round down")
    H.eq(v.join_number, "1a", "join number")
    H.eq(v.join_boolean, "truefalse", "join booleans")
    H.eq(v.join_decimal, "1.5", "join decimal")
    H.eq(v.join_one, "1", "JavaScript-style integral number")
    H.eq(v.join_tiny, "1e-7", "JavaScript-style tiny number")
    H.eq(v.join_millionth, "0.000001", "JavaScript-style millionth")
    H.eq(v.join_big, "100000000000000000000", "JavaScript-style large integer")
    H.eq(v.join_third, "0.3333333333333333", "shortest round-trip third")
    H.eq(v.join_rounding, "0.30000000000000004", "rounding artifact preserved")
    H.eq(v.eq_dot, true, "trailing decimal point parses")
    H.eq(v.letter, "a", "letter one")
    H.eq(v.letter_zero, "", "letter zero")
    H.eq(v.letter_past, "", "letter past end")
    H.eq(v.letter_round, "a", "letter fractional index")
    H.eq(v.letter_string, "b", "letter numeric string")
    H.eq(v.text_length, 3, "length")
    H.eq(v.contains, true, "contains case-insensitive")
    H.eq(v.contains_case, true, "contains lower needle")
    H.eq(v.contains_empty, true, "empty contains empty")
    H.eq(v.math_abs, 5, "mathop abs")
    H.eq(v.math_floor, 2, "mathop floor")
    H.eq(v.math_ceil, 3, "mathop ceiling")
    H.eq(v.math_sqrt, 3, "mathop sqrt")
    H.near(v.math_sin, 0.5, 1e-12, "mathop sin")
    H.near(v.math_cos, 0.5, 1e-12, "mathop cos")
    H.near(v.math_asin, 90, 1e-12, "mathop asin")
    H.near(v.math_acos, 90, 1e-12, "mathop acos")
    H.near(v.math_atan, 45, 1e-12, "mathop atan")
    H.near(v.math_ln, 1, 1e-12, "mathop ln")
    H.near(v.math_log, 2, 1e-12, "mathop log")
    H.eq(v.math_exp, 1, "mathop e^")
    H.eq(v.math_pow10, 100, "mathop 10^")
    H.eq(v.math_unknown, 0, "unknown mathop")
    H.eq(v.tan_positive, true, "tan 90")
    H.eq(v.tan_negative, true, "tan -90")
    H.near(v.tan_45, 1, 1e-10, "tan 45")
    H.eq(v.ceil_alias, 3, "ceil alias")
    H.eq(v.native_math, 14, "native arithmetic")
    H.eq(v.native_mod, 2, "native floored modulo")
end

print("PASS test_operators")
