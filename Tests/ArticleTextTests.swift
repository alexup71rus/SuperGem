import XCTest
@testable import SuperGem

final class ArticleTextTests: XCTestCase {
    func testKeepsArticleStructureAndDecodesEntities() throws {
        let article = try ArticleText.extract("""
        <!doctype html><html lang="ru"><head><title>Название сайта</title></head><body>
        <nav>Меню сайта</nav><main><nav>Каталог</nav><article>
        <header><h1>Кошки &amp; собаки</h1><ul class="DetailSidebar-module_abc_sidebar"><li>Рубрика</li></ul></header>
        <p>Обычный <em>текст</em>, затем ссылка на <a href="https://example.test/">Caf&eacute;<span class="sr-only"> (opens in new tab)</span></a>.</p>
        <h2>Раздел&nbsp;2</h2><p>&#x1F680; &#1046; &lt;b&gt; &amp;lt;</p>
        <table><tr><th>Название</th><th>Число</th></tr><tr><td>Строка</td><td>17</td></tr></table>
        <p>До<br>После</p>
        <blockquote>Цитата</blockquote><ul><li>Первый</li><li>Второй</li></ul>
        <section class="RelatedPosts-module_abc_root"><p>Похожие статьи</p></section>
        </article></main><footer>Подвал</footer></body></html>
        """)
        XCTAssertEqual(article.title, "Кошки & собаки")
        XCTAssertEqual(article.text, """
        Кошки & собаки

        Обычный текст, затем ссылка на Café.

        Раздел 2

        🚀 Ж <b> &lt;

        Название | Число

        Строка | 17

        До

        После

        Цитата

        Первый

        Второй
        """)
    }

    func testFiltersHiddenInteractiveAndExternalContent() throws {
        let article = try ArticleText.extract("""
        <!DOCTYPE html SYSTEM "file:///outside.dtd">
        <html><head><meta property="og:title" content="Standalone &amp; readable"><title>Site title</title>
        <link rel="stylesheet" href="https://example.test/styles.css"></head><body>
        <main><p>Hello<img src="https://example.test/image.png"> world.</p>
        <script src="https://example.test/script.js">document.write('script leak')</script>
        <style>.example::before { content: 'style leak' }</style>
        <template><p>template leak</p></template><noscript>noscript leak</noscript>
        <iframe src="https://example.test/frame">frame leak</iframe><svg><text>svg leak</text></svg>
        <p hidden>hidden leak</p><p aria-hidden="true">aria leak</p>
        <p style="DISPLAY: none !important">display leak</p><p style="visibility: hidden">visibility leak</p>
        <div role="navigation">navigation leak</div><aside>sidebar leak</aside><form>form leak</form>
        <pre>let result = 1\n  + 2</pre></main></body></html>
        """)
        XCTAssertEqual(article.title, "Standalone & readable")
        XCTAssertEqual(article.text, "Hello world.\n\nlet result = 1\n  + 2")
    }

    func testShortRecommendedArticleDoesNotReplaceMainContent() throws {
        let article = try ArticleText.extract("""
        <header>Site chrome</header><div role="main"><h1>Primary page</h1>
        <p>This introduction is part of the main page and explains what the reader came here to learn.</p>
        <p>Useful information follows in this paragraph with more details about the same topic.</p>
        <article><a href="/other">A short link to another article</a></article></div>
        """)
        XCTAssertEqual(article.title, "Primary page")
        XCTAssertTrue(article.text.contains("Useful information follows"))
        XCTAssertFalse(article.text.contains("Site chrome"))
    }

    func testFallsBackToBodyAndRecoversUnclosedParagraphs() throws {
        let article = try ArticleText.extract("<title>A plain page</title><div><h2>Section</h2><p>First<p>Second")
        XCTAssertEqual(article.title, "A plain page")
        XCTAssertEqual(article.text, "Section\n\nFirst\n\nSecond")
    }

    func testReportsNoReadableContent() {
        for html in ["", "  ", "<title>Title alone</title><nav>Links</nav><script>hidden</script>"] {
            XCTAssertThrowsError(try ArticleText.extract(html)) { error in
                XCTAssertEqual(error as? ArticleText.ExtractionError, .empty)
            }
        }
    }
}
