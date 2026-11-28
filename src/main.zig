const std = @import("std");

const ChanError = error{
    Closed,
    OutOfMemory,
    NotImplemented,
    DataCorruption,
};

fn Chan(comptime T: type) type {
    return BufferedChan(T, 0);
}

fn BufferedChan(comptime T: type, comptime bufSize: u8) type {
    return struct {
        const Self = @This();
        const bufType = [bufSize]?T;
        buf: bufType = [_]?T{null} ** bufSize,
        closed: bool = false,
        mut: std.Thread.Mutex = std.Thread.Mutex{},
        alloc: std.mem.Allocator = undefined,
        recvQ: std.ArrayList(*Receiver) = undefined,
        sendQ: std.ArrayList(*Sender) = undefined,

        // represents a thread waiting on recv
        const Receiver = struct {
            mut: std.Thread.Mutex = std.Thread.Mutex{},
            cond: std.Thread.Condition = std.Thread.Condition{},
            data: ?T = null,
            done: bool = false,

            fn putDataAndSignal(self: *@This(), data: T) void {
                self.mut.lock();
                defer self.mut.unlock();
                self.data = data;
                self.done = true;
                self.cond.signal();
            }
        };

        // represents a thread waiting on send
        const Sender = struct {
            mut: std.Thread.Mutex = std.Thread.Mutex{},
            cond: std.Thread.Condition = std.Thread.Condition{},
            data: T,
            done: bool = false,

            fn getDataAndSignal(self: *@This()) T {
                self.mut.lock();
                defer self.mut.unlock();
                const data = self.data;
                self.done = true;
                self.cond.signal();
                return data;
            }
        };

        fn init(alloc: std.mem.Allocator) Self {
            return Self{
                .alloc = alloc,
                .recvQ = std.ArrayList(*Receiver).init(alloc),
                .sendQ = std.ArrayList(*Sender).init(alloc),
            };
        }

        fn deinit(self: *Self) void {
            self.recvQ.deinit();
            self.sendQ.deinit();
        }

        fn close(self: *Self) void {
            self.mut.lock();
            defer self.mut.unlock();
            self.closed = true;
        }

        fn capacity(self: *Self) u8 {
            return self.buf.len;
        }

        fn debugBuf(self: *Self) void {
            std.debug.print("{d} Buffer debug\n", .{std.time.milliTimestamp()});
            for (self.buf, 0..) |item, i| {
                if (item) |unwrapped| {
                    std.debug.print("[{d}] = {d}\n", .{ i, unwrapped });
                }
            }
        }

        fn len(self: *Self) u8 {
            var i: u8 = 0;
            for (self.buf) |item| {
                if (item) |_| {
                    i += 1;
                } else {
                    break;
                }
            }
            return i;
        }

        fn send(self: *Self, data: T) ChanError!void {
            self.mut.lock();
            errdefer self.mut.unlock();
            if (self.closed) return ChanError.Closed;

            // case: receiver already waiting
            // pull receiver (if any) and give it data. Signal receiver that it's done waiting.
            if (self.recvQ.items.len > 0) {
                defer self.mut.unlock();
                var receiver: *Receiver = self.recvQ.orderedRemove(0);
                receiver.putDataAndSignal(data);
                return;
            }

            // case: room in buffer
            const l = self.len();
            if (l < self.capacity() and bufSize > 0) {
                defer self.mut.unlock();

                // insert into first null spot in buffer
                self.buf[l] = data;
                return;
            }

            // hold on sender queue. Receivers will signal when they take data.
            var sender = Sender{ .data = data };

            // prime condition
            sender.mut.lock(); // cond.wait below will unlock it and wait until signal, then relock it
            defer sender.mut.unlock(); // unlocks the relock

            try self.sendQ.append(&sender); // make visible to other threads
            self.mut.unlock(); // allow all other threads to proceed. This thread is done reading/writing

            // now just wait for receiver to signal sender
            while (!sender.done) {
                sender.cond.wait(&sender.mut);
            }
            return;
        }

        fn recv(self: *Self) ChanError!T {
            self.mut.lock();
            errdefer self.mut.unlock();
            if (self.closed) return ChanError.Closed;

            // case: value in buffer
            const l = self.len();
            if (l > 0 and bufSize > 0) {
                defer self.mut.unlock();
                const val = self.buf[0] orelse return ChanError.DataCorruption;

                // advance items in buffer
                if (l > 1) {
                    for (self.buf[1..l], 0..l - 1) |item, i| {
                        self.buf[i] = item;
                    }
                }
                self.buf[l - 1] = null;

                // top up buffer with a waiting sender, if any
                if (self.sendQ.items.len > 0) {
                    var sender: *Sender = self.sendQ.orderedRemove(0);
                    const valFromSender: T = sender.getDataAndSignal();
                    self.buf[l - 1] = valFromSender;
                }

                return val;
            }

            // case: sender already waiting
            // pull sender and take its data. Signal sender that it's done waiting.
            if (self.sendQ.items.len > 0) {
                defer self.mut.unlock();
                var sender: *Sender = self.sendQ.orderedRemove(0);
                const data: T = sender.getDataAndSignal();
                return data;
            }

            // hold on receiver queue. Senders will signal when they take it.
            var receiver = Receiver{};

            // prime condition
            receiver.mut.lock();
            defer receiver.mut.unlock();

            try self.recvQ.append(&receiver);
            self.mut.unlock();

            // now wait for sender to signal receiver
            while (!receiver.done) {
                receiver.cond.wait(&receiver.mut);
            }
            // sender should have put data in .data
            if (receiver.data) |data| {
                return data;
            } else {
                return ChanError.DataCorruption;
            }
        }
    };
}

pub fn main() !void {
    var c = BufferedChan(u8, 10){};
    std.debug.print("Capacity: {}\n", .{c.capacity()});
    std.debug.print("Len: {}\n", .{c.len()});
}

test "unbufferedChan" {
    // create channel of u8
    const T = Chan(u8);
    var chan = T.init(std.testing.allocator);
    defer chan.deinit();

    // spawn thread that immediately waits on channel
    const thread = struct {
        fn func(c: *T) !void {
            const val = try c.recv();
            std.debug.print("{d} Thread Received {d}\n", .{ std.time.milliTimestamp(), val });
        }
    };
    const t = try std.Thread.spawn(.{}, thread.func, .{&chan});
    defer t.join();

    // let thread wait a bit before sending value
    std.time.sleep(1_000_000_000);

    var val: u8 = 10;
    std.debug.print("{d} Main Sending {d}\n", .{ std.time.milliTimestamp(), val });
    try chan.send(val);
}

test "bidirectional unbufferedChan" {
    std.debug.print("\n", .{});

    const T = Chan(u8);
    var chan = T.init(std.testing.allocator);
    defer chan.deinit();

    const thread = struct {
        fn func(c: *T) !void {
            std.time.sleep(2_000_000_000);
            const val = try c.recv();
            std.debug.print("{d} Thread Received {d}\n", .{ std.time.milliTimestamp(), val });
            std.time.sleep(1_000_000_000);
            std.debug.print("{d} Thread Sending {d}\n", .{ std.time.milliTimestamp(), val + 1 });
            try c.send(val + 1);
            std.time.sleep(2_000_000_000);
            std.debug.print("{d} Thread Sending {d}\n", .{ std.time.milliTimestamp(), val + 100 });
            try c.send(val + 100);
            std.debug.print("{d} Thread Exit\n", .{std.time.milliTimestamp()});
        }
    };

    const t = try std.Thread.spawn(.{}, thread.func, .{&chan});
    defer t.join();

    std.time.sleep(1_000_000_000);
    var val: u8 = 10;
    std.debug.print("{d} Main Sending {d}\n", .{ std.time.milliTimestamp(), val });
    try chan.send(val);
    val = try chan.recv();
    std.debug.print("{d} Main Received {d}\n", .{ std.time.milliTimestamp(), val });
    val = try chan.recv();
    std.debug.print("{d} Main Received {d}\n", .{ std.time.milliTimestamp(), val });
}

test "buffered Chan" {
    std.debug.print("\n", .{});

    const T = BufferedChan(u8, 3);
    var chan = T.init(std.testing.allocator);
    defer chan.deinit();

    const thread = struct {
        fn func(c: *T) !void {
            std.time.sleep(2_000_000_000);
            std.debug.print("{d} Thread Receiving\n", .{std.time.milliTimestamp()});
            var val = try c.recv();
            std.debug.print("{d} Thread Received {d}\n", .{ std.time.milliTimestamp(), val });
            std.time.sleep(1_000_000_000);
            std.debug.print("{d} Thread Receiving\n", .{std.time.milliTimestamp()});
            val = try c.recv();
            std.debug.print("{d} Thread Received {d}\n", .{ std.time.milliTimestamp(), val });
            std.time.sleep(1_000_000_000);
            std.debug.print("{d} Thread Receiving\n", .{std.time.milliTimestamp()});
            val = try c.recv();
            std.debug.print("{d} Thread Received {d}\n", .{ std.time.milliTimestamp(), val });
            std.time.sleep(1_000_000_000);
            std.debug.print("{d} Thread Receiving\n", .{std.time.milliTimestamp()});
            val = try c.recv();
            std.debug.print("{d} Thread Received {d}\n", .{ std.time.milliTimestamp(), val });
        }
    };

    const t = try std.Thread.spawn(.{}, thread.func, .{&chan});
    defer t.join();

    std.time.sleep(1_000_000_000);
    var val: u8 = 10;
    std.debug.print("{d} Main Sending {d}\n", .{ std.time.milliTimestamp(), val });
    try chan.send(val);
    std.debug.print("{d} Main Sent {d}\n", .{ std.time.milliTimestamp(), val });

    val = 11;
    std.debug.print("{d} Main Sending {d}\n", .{ std.time.milliTimestamp(), val });
    try chan.send(val);
    std.debug.print("{d} Main Sent {d}\n", .{ std.time.milliTimestamp(), val });

    val = 12;
    std.debug.print("{d} Main Sending {d}\n", .{ std.time.milliTimestamp(), val });
    try chan.send(val);
    std.debug.print("{d} Main Sent {d}\n", .{ std.time.milliTimestamp(), val });

    val = 13;
    std.debug.print("{d} Main Sending {d}\n", .{ std.time.milliTimestamp(), val });
    try chan.send(val);
    std.debug.print("{d} Main Sent {d}\n", .{ std.time.milliTimestamp(), val });
}

test "chan of chan" {
    std.debug.print("\n", .{});

    const T = BufferedChan(u8, 3);
    const TofT = Chan(T);
    var chanOfChan = TofT.init(std.testing.allocator);
    defer chanOfChan.deinit();

    const thread = struct {
        fn func(cOC: *TofT) !void {
            std.time.sleep(2_000_000_000);
            std.debug.print("{d} Thread Receiving\n", .{std.time.milliTimestamp()});
            var c = try cOC.recv();
            std.debug.print("{d} Thread Received chan of chan: {any}\n", .{ std.time.milliTimestamp(), cOC });
            std.debug.print("{d} Thread pulling from chan buffer\n", .{std.time.milliTimestamp()});
            var val = try c.recv(); // should have value on buffer
            std.debug.print("{d} Thread received from chan: {d}\n", .{ std.time.milliTimestamp(), val });
        }
    };

    const t = try std.Thread.spawn(.{}, thread.func, .{&chanOfChan});
    defer t.join();

    std.time.sleep(1_000_000_000);
    var val: u8 = 10;
    var chan = T.init(std.testing.allocator);
    defer chan.deinit();
    std.debug.print("{d} Main sending u8 to chan {d}\n", .{ std.time.milliTimestamp(), val });
    try chan.send(val);

    std.debug.print("{d} Main sending chan across chanOfChan\n", .{std.time.milliTimestamp()});
    try chanOfChan.send(chan);
}
