extern fn checked_add(a: c_int, b: c_int) c_int;
export fn probe_add(a: c_int, b: c_int) c_int {
    return checked_add(a, b);
}
