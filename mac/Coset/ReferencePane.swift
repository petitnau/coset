import SwiftUI

struct ReferencePane: View {
    @ObservedObject var p: Project
    @ObservedObject var navigation: ReferenceNavigation
    @State private var query = ""
    @State private var scope = ReferenceReport.Scope.all
    @State private var labels = [ReferenceKey]()
    @State private var citations = [ReferenceKey]()
    @State private var searching = false
    @State private var expanded = Set<Bool>([true, false])
    @State private var returning: ReferenceKey?
    private var numbers: [String: String] { p.result?.labelNumbers ?? [:] }

    private struct Search: Equatable {
        let report: UUID?
        let term: String
        let numbers: [String: String]
        let scope: ReferenceReport.Scope
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let report = navigation.report {
                if let key = navigation.focus {
                    detail(key, report)
                } else {
                    overview(report)
                }
            } else if p.master == nil {
                message("Choose a main document.")
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear { navigation.updateReport() }
        .onDisappear { navigation.releaseReportIfHidden() }
        .task(id: Search(report: navigation.report?.id, term: query, numbers: numbers, scope: scope)) {
            guard let report = navigation.report else { return }
            let term = query
            let filter = scope
            let values = numbers
            searching = true
            if !term.isEmpty {
                do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
            }
            let matches = await Task.detached(priority: .userInitiated) {
                let found = report.matching(term, numbers: values, scope: filter)
                return (found.filter { !$0.citation }, found.filter { $0.citation })
            }.value
            guard !Task.isCancelled, navigation.report?.id == report.id else { return }
            labels = matches.0
            citations = matches.1
            searching = false
        }
    }

    private func message(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary)
            .multilineTextAlignment(.center).padding(14).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private func overview(_ report: ReferenceReport) -> some View {
        HStack(spacing: 6) {
            TextField("Title, author or key", text: $query).textFieldStyle(.roundedBorder)
                .overlay(alignment: .trailing) {
                    if navigation.checking || searching { ProgressView().controlSize(.mini).padding(.trailing, 6) }
                    else if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).foregroundStyle(.secondary).padding(.trailing, 6)
                            .accessibilityLabel("Clear search")
                    }
                }
            Menu {
                Picker("Show", selection: $scope) {
                    ForEach(ReferenceReport.Scope.allCases, id: \.self) { option in
                        Text(option.rawValue).tag(option)
                    }
                }.pickerStyle(.inline)
            } label: {
                Image(systemName: "line.3.horizontal.decrease.circle" + (scope == .all ? "" : ".fill"))
                    .foregroundStyle(scope == .all ? Color.secondary : Color.accentColor)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("Filter references").accessibilityValue(scope.rawValue).help("Filter references")
        }.padding(9)
        if scope != .all {
            HStack(spacing: 6) {
                Text(scope.rawValue).font(.callout).lineLimit(1)
                Spacer()
                Button { scope = .all } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).accessibilityLabel("Clear filter").help("Clear filter")
            }.foregroundStyle(.secondary).padding(.horizontal, 12).padding(.bottom, 6)
        }
        if labels.isEmpty && citations.isEmpty && !searching {
            message(query.isEmpty && scope == .all ? "No labels or citations" : "No results")
        } else {
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        group(false, labels, report)
                        group(true, citations, report)
                    }
                    .padding(.horizontal, 7).padding(.bottom, 12)
                }
                .onAppear {
                    if let key = returning {
                        DispatchQueue.main.async { reader.scrollTo(key, anchor: .center) }
                    }
                }
            }
        }
    }

    @ViewBuilder private func group(_ citation: Bool, _ keys: [ReferenceKey], _ report: ReferenceReport) -> some View {
        if !keys.isEmpty {
            let open = expanded.contains(citation) || !query.isEmpty || (citation && labels.isEmpty)
            Button {
                if !expanded.insert(citation).inserted { expanded.remove(citation) }
            } label: {
                HStack(spacing: 5) {
                    if query.isEmpty && !(citation && labels.isEmpty) {
                        Image(systemName: open ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold)).frame(width: 11)
                    }
                    Subheading(citation ? "Citations" : "Labels")
                    Spacer()
                    Text("\(keys.count)").monospacedDigit().font(.caption)
                }
                .foregroundStyle(.secondary).padding(.horizontal, 6).padding(.vertical, 5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(!query.isEmpty || (citation && labels.isEmpty))
            if open {
                ForEach(keys, id: \.self) { key in
                    if let entry = report.entries[key] {
                        let title = entry.title(key, numbers)
                        Button {
                            returning = key
                            navigation.focus = key
                        } label: {
                            HStack(alignment: .top, spacing: 7) {
                                Image(systemName: citation ? "book.closed" : "number")
                                    .font(.system(size: 11.5)).foregroundStyle(.secondary).frame(width: 14, height: 16)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: title).lineLimit(2).multilineTextAlignment(.leading)
                                    let detail = entry.credit.isEmpty ? (title == key.name ? "" : key.name) : entry.credit
                                    if !detail.isEmpty {
                                        Text(verbatim: detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }
                                Spacer(minLength: 0)
                                if !entry.uses.isEmpty {
                                    Text("\(entry.uses.count)").monospacedDigit().font(.caption)
                                        .foregroundStyle(.secondary)
                                        .accessibilityLabel("\(entry.uses.count) references")
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 5)
                        }
                        .buttonStyle(HoverButton()).id(key).help(title == key.name ? title : title + "\n" + key.name)
                    }
                }
            }
        }
    }

    @ViewBuilder private func detail(_ key: ReferenceKey, _ report: ReferenceReport) -> some View {
        Button {
            returning = key
            expanded.insert(key.citation)
            navigation.focus = nil
        } label: {
            Label(query.isEmpty ? "References" : "Results", systemImage: "chevron.left").font(.callout)
        }
        .buttonStyle(HoverButton()).foregroundStyle(Color.accentColor).padding(.top, 5).padding(.leading, 5)
        if let entry = report.entries[key] {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    let title = entry.title(key, numbers)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: title).font(.headline).fixedSize(horizontal: false, vertical: true)
                        if !entry.credit.isEmpty { Text(verbatim: entry.credit).font(.callout) }
                        if title != key.name {
                            Text(verbatim: key.name).font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .textSelection(.enabled).padding(.horizontal, 6).padding(.vertical, 7)
                    if !key.citation && !entry.duplicate && !entry.unresolved {
                        Button("Rename Label…") { p.showReplacement(label: key.name) }
                            .buttonStyle(.link).padding(.horizontal, 6).padding(.bottom, 4)
                            .disabled(!p.canEdit)
                    }
                    if entry.unresolved || entry.duplicate {
                        Label(entry.duplicate ? "Duplicate definitions" : "Definition not found",
                              systemImage: "exclamationmark.triangle")
                            .font(.callout).foregroundStyle(.secondary).padding(.horizontal, 6)
                    }
                    if !entry.definitions.isEmpty {
                        Subheading(entry.duplicate ? "Definitions" : "Definition").padding(6)
                        locations(entry.definitions, report, definition: true)
                    }
                    Subheading(key.citation ? "Cited by" : "Referenced by").padding(6)
                    if entry.uses.isEmpty && (!key.citation || report.bibliographyUses.isEmpty) {
                        Text("No direct uses").font(.caption).foregroundStyle(.secondary).padding(6)
                    }
                    locations(entry.uses, report, definition: false)
                    if key.citation, !entry.definitions.isEmpty, !report.bibliographyUses.isEmpty {
                        Subheading("Included by").padding(6)
                        locations(report.bibliographyUses, report, definition: false)
                    }
                }
                .padding(.horizontal, 6).padding(.bottom, 12)
            }
            .id(key).disabled(navigation.checking)
        } else {
            message("This key is no longer in the paper.")
        }
    }

    private func locations(_ places: [ReferenceReport.Location], _ report: ReferenceReport, definition: Bool) -> some View {
        ForEach(places) { place in
            Button {
                navigation.visit(place, in: report.id)
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    if !definition, let heading = place.passage(numbers) {
                        Text(verbatim: heading).fontWeight(.medium).lineLimit(2)
                    }
                    if !definition || places.count > 1 {
                        Text(verbatim: place.detail).font(.callout).lineLimit(3).foregroundStyle(Paint.body)
                    }
                    HStack(spacing: 4) {
                        Text(verbatim: place.path).lineLimit(1).truncationMode(.middle)
                        Text("· \(place.line)").fixedSize()
                        if place.proposed { Text("Proposed").foregroundStyle(.secondary) }
                    }
                    .font(.caption).foregroundStyle(Color.accentColor)
                }
                .multilineTextAlignment(.leading).padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(HoverButton()).help("Go to \(place.path), line \(place.line)")
        }
    }
}
