//! A limiter that counts bytes from the start, as a store that opens holding them does.
const pressure = @import("glowcap").foundation.pressure;

pub fn holding(marks: pressure.Marks, kept: u64) !pressure.Limiter {
    var limiter = pressure.Limiter.init(marks);
    try limiter.recount(marks, kept);
    return limiter;
}
