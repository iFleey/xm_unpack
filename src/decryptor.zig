const core = @import("xm/decode/core.zig");

pub const DecodedAudio = core.DecodedAudio;
pub const HeaderProbe = core.HeaderProbe;
pub const DecodeArtifacts = core.DecodeArtifacts;
pub const XmDecodePipeline = core.XmDecodePipeline;

pub const openXmDecodePipeline = core.openXmDecodePipeline;
pub const buildDecodeArtifacts = core.buildDecodeArtifacts;
pub const decodeXmAudioAlloc = core.decodeXmAudioAlloc;
pub const probeXmHeaderSample = core.probeXmHeaderSample;
pub const runStage2Transform = core.runStage2Transform;
