/// <reference lib="deno.unstable" />

// A catch binding can be any value, including a proxy that throws on conversion.
// Use the parsed catch parameter so ordinary strings and comments stay out of it.
export default {
	name: "glowcap",
	rules: {
		"thrown-text": {
			create(context) {
				if (!context.filename.endsWith(".ts") || /(^|[/\\])test[/\\]/.test(context.filename)) return {};
				return {
					CallExpression(node) {
						if (node.callee.type !== "Identifier" || node.callee.name !== "String") return;
						const value = node.arguments[0];
						if (value?.type !== "Identifier") return;
						for (const parent of context.sourceCode.getAncestors(node)) {
							if (parent.type !== "CatchClause" || parent.param?.type !== "Identifier") continue;
							if (parent.param.name !== value.name) continue;
							context.report({
								node,
								message: "Use thrownText or thrownMessage to format a caught value.",
							});
							return;
						}
					},
				};
			},
		},
	},
} satisfies Deno.lint.Plugin;
