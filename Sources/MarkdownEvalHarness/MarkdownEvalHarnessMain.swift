import Foundation
import MarkdownEvalCore

@MainActor
@main
struct MarkdownEvalHarnessMain {
    static func main() {
        let exitCode = run(arguments: Array(CommandLine.arguments.dropFirst()))
        Foundation.exit(exitCode)
    }

    static func run(arguments: [String]) -> Int32 {
        let options: MarkdownEvalCLIOptions
        do {
            options = try MarkdownEvalCLIOptions.parse(arguments)
        } catch {
            writeStdErr("error: \(error.localizedDescription)\n\n\(MarkdownEvalCLIOptions.usageText)\n")
            return 2
        }

        if options.showHelp {
            print(MarkdownEvalCLIOptions.usageText)
            return 0
        }

        let commonMarkCases: [CommonMarkSpecCase]
        let gfmFixtures: MarkdownExtensionFixtureSet
        let mermaidFixtures: MarkdownExtensionFixtureSet
        let mermaidXSSFixtures: MermaidXSSFixtureSet
        let docsFiles: [MarkdownDocsFile]?
        let baseline: MarkdownEvalBaseline

        do {
            commonMarkCases = try MarkdownEvalCorpus.loadBundledCommonMarkSpec()
            gfmFixtures = try MarkdownEvalCorpus.loadBundledGFMFixtures()
            mermaidFixtures = try MarkdownEvalCorpus.loadBundledMermaidFixtures()
            mermaidXSSFixtures = try MarkdownEvalCorpus.loadBundledMermaidXSSFixtures()
            if !options.docsDirectoryPaths.isEmpty {
                let urls = options.docsDirectoryPaths.map { URL(fileURLWithPath: $0) }
                docsFiles = try MarkdownEvalCorpus.discoverDocsFiles(in: urls)
            } else {
                docsFiles = nil
            }
            if let baselinePath = options.baselinePath {
                baseline = try MarkdownEvalBaseline.load(from: URL(fileURLWithPath: baselinePath))
                try baseline.validate()
            } else {
                baseline = MarkdownEvalBaseline(
                    policyExclusions: MarkdownEvalBaseline.defaultPolicyExclusions,
                    categories: [:]
                )
            }
        } catch {
            writeStdErr("error: failed to load markdown evaluation configuration: \(error.localizedDescription)\n")
            return 2
        }

        let webViewSession: MermaidWebViewEvaluator.Session?
        let mermaidWebViewSummary: MarkdownMermaidWebViewSummary?
        if options.verifyMermaidWebView {
            let session = MermaidWebViewEvaluator.Session()
            webViewSession = session
            mermaidWebViewSummary = session.evaluate(
                cases: mermaidFixtures.cases,
                xssCases: mermaidXSSFixtures.cases
            )
        } else {
            webViewSession = nil
            mermaidWebViewSummary = nil
        }
        defer {
            webViewSession?.tearDown()
        }

        let scorecard: MarkdownEvalScorecard
        if let session = webViewSession {
            scorecard = MarkdownEvalRunner.run(
                commonMarkCases: commonMarkCases,
                gfmCases: gfmFixtures.cases,
                mermaidCases: mermaidFixtures.cases,
                docsFiles: docsFiles,
                baseline: baseline,
                categoryFilter: options.categoryFilter,
                mermaidWebView: mermaidWebViewSummary,
                docsMermaidVerifier: { file, previewHTML, expectedBlockCount in
                    session.verifyDocumentHTML(
                        previewHTML,
                        plainText: file.content,
                        expectedBlockCount: expectedBlockCount
                    )
                }
            )
        } else {
            scorecard = MarkdownEvalRunner.run(
                commonMarkCases: commonMarkCases,
                gfmCases: gfmFixtures.cases,
                mermaidCases: mermaidFixtures.cases,
                docsFiles: docsFiles,
                baseline: baseline,
                categoryFilter: options.categoryFilter,
                mermaidWebView: nil
            )
        }

        let markdown = MarkdownEvalScorecardMarkdown.render(scorecard)
        print(markdown)

        do {
            if let jsonOutPath = options.jsonOutPath {
                let url = URL(fileURLWithPath: jsonOutPath)
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                let data = try scorecard.encodeJSON()
                try data.write(to: url, options: .atomic)
            }

            if let markdownOutPath = options.markdownOutPath {
                let url = URL(fileURLWithPath: markdownOutPath)
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try markdown.write(to: url, atomically: true, encoding: .utf8)
            }

            if let writeBaselinePath = options.writeBaselinePath {
                let url = URL(fileURLWithPath: writeBaselinePath)
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                let data = try scorecard.makeBaselineSnapshot().encodeJSON()
                try data.write(to: url, options: .atomic)
            }
        } catch {
            writeStdErr("error: failed to write scorecard output: \(error.localizedDescription)\n")
            return 1
        }

        return scorecard.gate.passed ? 0 : 1
    }

    private static func writeStdErr(_ text: String) {
        FileHandle.standardError.write(Data(text.utf8))
    }
}
