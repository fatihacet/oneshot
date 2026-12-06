import OneShotCore
import Testing

struct FolderListingPageTests {
    @Test func encodesEachPathComponent() {
        #expect(FolderListingPage.relativeHref(for: "my docs/a#1.txt") == "my%20docs/a%231.txt")
    }

    @Test func listsFilesSortedAndEscaped() {
        let html = FolderListingPage.html(title: "<site>", files: [
            (path: "b.txt", href: "b.txt"),
            (path: "a & b.txt", href: "a%20&%20b.txt"),
        ])
        #expect(html.contains("<title>&lt;site&gt;</title>"))
        #expect(html.contains("<a href=\"a%20&amp;%20b.txt\">a &amp; b.txt</a>"))
        let first = html.range(of: "a &amp; b.txt")!.lowerBound
        let second = html.range(of: ">b.txt<")!.lowerBound
        #expect(first < second)
    }
}
