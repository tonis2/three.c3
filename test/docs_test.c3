<*
 The Markdown in `docs/` against the API it describes.

	`c3c test --trust=full --test-filter three_tests::docs`

 The folder is the whole of the documentation: nothing compiles it into the
 engine, the MCP points agents at it where it lies, and a release ships it beside
 the binary. So these read the files themselves, the way an agent does.
*>
module three_tests::docs;

import std::core::test;
import std::io::file;

fn String doc(String name)
{
	return (String)file::load_temp(string::tformat("docs/%s", name))!!;
}

fn void the_docs_describe_the_surface() @test
{
	test::@check(doc("stats.md").contains("drawCalls"), "the stats block is described");
	test::@check(doc("differences.md").contains("Exactly one scene is rendered at a time"),
		"and so is every divergence from Three.js");
}

fn void the_docs_describe_the_click() @test
{
	String functions = doc("functions.md");
	test::@check(functions.contains("\n## three.onClick(fn)\n"), "onClick has its own entry");
	test::@check(functions.contains("\n## three.input.pointer\n"), "and so does the pointer it reads");
	test::@check(doc("differences.md").contains("onClick"), "and the differences say how it is not Three.js's");
}
