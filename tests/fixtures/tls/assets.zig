//! Public test credentials, never used for product trust or identity.
pub const ca_der = @embedFile("ca.der");
pub const certificate = @embedFile("server.pem");
pub const key = @embedFile("server.key");
