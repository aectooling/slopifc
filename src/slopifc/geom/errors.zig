//! Geometry failures preserved through preparation and cached mesh builds.
pub const Error = error{
    OutOfMemory,
    GeometryTooLarge,
    UnsupportedBooleanOperator,
    UnsupportedBooleanOperand,
    InvalidBoolean,
    BooleanCycle,
    BooleanDepthExceeded,
    BooleanOperationFailed,
    IncompleteGeometry,
};

/// Resource failures cannot turn into successful unsupported-geometry fallbacks.
pub fn propagateResource(err: anyerror) error{ OutOfMemory, GeometryTooLarge }!void {
    switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MeshTooLarge, error.GeometryTooLarge => return error.GeometryTooLarge,
        else => {},
    }
}
