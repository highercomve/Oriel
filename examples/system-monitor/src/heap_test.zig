const std = @import("std");
const heap = @import("oriel_heap");
const Sampler = @import("sampler.zig").Sampler;

test "sampler releases the Oriel heap after repeated samples" {
    const io = std.testing.io;
    {
        var sampler = Sampler.init(heap.gpa, io);
        defer sampler.deinit(io);

        for (0..3) |_| {
            var arena = std.heap.ArenaAllocator.init(heap.gpa);
            defer arena.deinit();
            _ = try sampler.sample(io, arena.allocator());
        }
    }
    try heap.checkLeaks();
}
