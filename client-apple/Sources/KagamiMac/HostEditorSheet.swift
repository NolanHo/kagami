// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

import SwiftUI

struct HostEditorSheet: View {
  @Environment(\.dismiss) private var dismiss
  let editing: HostProfile?
  let onSave: (HostProfile) -> Void

  @State private var name: String
  @State private var host: String
  @State private var portStr: String
  @State private var note: String
  @State private var fingerprint: String

  init(editing: HostProfile?, onSave: @escaping (HostProfile) -> Void) {
    self.editing = editing
    self.onSave = onSave
    _name = State(initialValue: editing?.name ?? "")
    _host = State(initialValue: editing?.host ?? "192.168.5.")
    _portStr = State(initialValue: String(editing?.port ?? 48910))
    _note = State(initialValue: editing?.note ?? "")
    _fingerprint = State(initialValue: editing?.fingerprint ?? "")
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      HStack {
        Image(systemName: "server.rack")
          .foregroundStyle(KagamiTheme.sakura)
          .font(.system(size: 18, weight: .semibold))
        Text(editing == nil ? "添加远程主机" : "编辑主机配置")
          .font(.system(size: 17, weight: .bold, design: .rounded))
          .foregroundStyle(KagamiTheme.textPrimary)
        Spacer()
      }

      VStack(alignment: .leading, spacing: 12) {
        fieldRow("主机名称", placeholder: "例如：nolan-arch / 卧室主力机", text: $name)
        HStack(spacing: 12) {
          fieldRow("IP 或域名", placeholder: "192.168.5.11", text: $host)
          VStack(alignment: .leading, spacing: 5) {
            Text("QUIC 端口")
              .font(.system(size: 11, weight: .semibold))
              .foregroundStyle(KagamiTheme.textSecondary)
            TextField("48910", text: $portStr)
              .textFieldStyle(.plain)
              .font(.system(size: 13, design: .monospaced))
              .foregroundStyle(KagamiTheme.textPrimary)
              .padding(.horizontal, 10)
              .padding(.vertical, 8)
              .background(KagamiTheme.inputBg, in: RoundedRectangle(cornerRadius: 8))
              .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.14)))
              .frame(width: 92)
          }
        }
        fieldRow("备注（选填）", placeholder: "CachyOS • AMD 780M", text: $note)
        fieldRow(
          "TLS SHA-256 指纹（局域网可留空）", placeholder: "AA:BB:CC:...", text: $fingerprint, mono: true)
      }

      HStack {
        Spacer()
        Button("取消") { dismiss() }
          .buttonStyle(.plain)
          .foregroundStyle(KagamiTheme.textSecondary)
          .padding(.horizontal, 14)
          .padding(.vertical, 7)

        Button("保存并连接") {
          let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
          guard !cleanHost.isEmpty else { return }
          let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
          let profile = HostProfile(
            id: editing?.id ?? UUID(),
            name: cleanName.isEmpty ? cleanHost : cleanName,
            host: cleanHost,
            port: UInt16(portStr) ?? 48910,
            fingerprint: fingerprint.trimmingCharacters(in: .whitespacesAndNewlines),
            note: note.trimmingCharacters(in: .whitespacesAndNewlines)
          )
          onSave(profile)
          dismiss()
        }
        .buttonStyle(.plain)
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(
          KagamiTheme.sakuraGradient, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
      }
    }
    .padding(22)
    .frame(width: 440)
    .background(KagamiTheme.bgMid)
    .preferredColorScheme(.dark)
  }

  private func fieldRow(
    _ label: String, placeholder: String, text: Binding<String>, mono: Bool = false
  ) -> some View {
    VStack(alignment: .leading, spacing: 5) {
      Text(label)
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(KagamiTheme.textSecondary)
      TextField(placeholder, text: text)
        .textFieldStyle(.plain)
        .font(mono ? .system(size: 12, design: .monospaced) : .system(size: 13))
        .foregroundStyle(KagamiTheme.textPrimary)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(KagamiTheme.inputBg, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.14)))
    }
  }
}
