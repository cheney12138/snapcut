#!/bin/bash
# 公共 Pure Core 源文件真源清单：供各 standalone test-*.sh 复用，兼顾「零手工拷贝漂移」与「~10s 极速编译」。
# 用法：在仓库根目录 `source scripts/_core_sources.sh`

# 1. MCP / 协议与历史记录核心源组（与 project.yml 中 snapcut-mcp Target 严格同步）
SNAPCUT_CORE_MCP_SOURCES=(
    Sources/Core/Domain/AIExportPolicy.swift
    Sources/Core/Domain/AISavingsAuditModel.swift
    Sources/Core/Domain/AgentHostModel.swift
    Sources/Core/Domain/AnnotationModel.swift
    Sources/Core/Domain/AnnotationEditing.swift
    Sources/Core/Domain/AnnotationManifestFormatter.swift
    Sources/Core/Domain/RGBAColor.swift
    Sources/Core/Domain/HistoryRecord.swift
    Sources/Core/Domain/HistoryDiskCodec.swift
    Sources/Core/Domain/RecordingModel.swift
    Sources/Core/Domain/RecordingTranscriptModel.swift
    Sources/Core/Domain/CaptureSemanticContextModel.swift
    Sources/Core/Domain/RecordingMotionDiagnostics.swift
    Sources/Core/Domain/RecordingTimelineModel.swift
    Sources/Core/Domain/MCPProtocolModel.swift
    Sources/Core/Shared/Log.swift
)

# 2. MCPHelper 端到端编译源（不含入口 main.swift）
SNAPCUT_MCP_HELPER_SOURCES=(
    MCPHelper/HistoryDiskReader.swift
    MCPHelper/MCPToolDispatcher.swift
    Sources/Adapters/Recording/OfflineSpeechTranscriber.swift
    Sources/Adapters/Recording/VideoStoryboardGenerator.swift
    "${SNAPCUT_CORE_MCP_SOURCES[@]}"
)

# 3. 导出与设置核心源组
SNAPCUT_CORE_SETTINGS_SOURCES=(
    Sources/Core/Domain/RGBAColor.swift
    Sources/Core/Shared/Log.swift
    Sources/Core/Domain/AnnotationModel.swift
    Sources/Core/Domain/ImageExportPolicy.swift
    Sources/Core/Domain/ColorHistoryModel.swift
    Sources/Core/Domain/SensitiveTextDetector.swift
    Sources/Core/Domain/RecordingModel.swift
    Sources/Core/Domain/AIExportPolicy.swift
    Sources/Core/Domain/AgentHostModel.swift
    Sources/Core/Domain/AppSettings.swift
    Sources/Core/Domain/AppSettingsTransfer.swift
)

# 4. 录制与端口核心源组（依赖 Ports.swift 的测试统一复用）
SNAPCUT_CORE_PORTS_SOURCES=(
    Sources/Core/Domain/AIExportPolicy.swift
    Sources/Core/Domain/AgentHostModel.swift
    Sources/Core/Domain/AnnotationModel.swift
    Sources/Core/Domain/HistoryRecord.swift
    Sources/Core/Domain/ImageExportPolicy.swift
    Sources/Core/Domain/MultiDisplayRecordingModel.swift
    Sources/Core/Domain/OrthogonalTableGridAnalyzer.swift
    Sources/Core/Domain/RGBAColor.swift
    Sources/Core/Domain/RecordingModel.swift
    Sources/Core/Domain/RecordingTranscriptModel.swift
    Sources/Core/Domain/CaptureSemanticContextModel.swift
    Sources/Core/Domain/RecordingMotionDiagnostics.swift
    Sources/Core/Domain/RecordingTimelineModel.swift
    Sources/Core/Domain/SensitiveTextDetector.swift
    Sources/Core/Domain/SmartSelectionModel.swift
    Sources/Core/Domain/StructuredOCR.swift
    Sources/Core/Ports/Ports.swift
    Sources/Core/Shared/Log.swift
)
