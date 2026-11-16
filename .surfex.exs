# Surfex keeps macaw_live's spec, tests and code aligned (macaw spec/00 §4.1). Spec units are
# the spec's headings, identified by their `{#anchor}`; each carries its test hints.
#
# A spec file joins `sources` when the work item that builds it lands, so the status judges
# only what is built: a test hint can't be deferred, and the spec is written ahead of the
# code (spec/00 §6, the order of work). Each later proposal adds its files.
[
  sources: [
    "spec/README.md",
    "spec/00-overview.md",
    "spec/01-processes.md",
    "spec/08-not-carried-over.md"
  ],
  heading_ids: ~r/\{#(?<id>[a-z0-9-]+)\}\s*$/,
  tests: ["test/**/*_test.exs"],
  require: [code: [:implements, :excuses], test_hint: [:verifies]],
  adoption: :trust,
  classes: [
    {"type", "types document the functions' contracts, which carry the relation"},
    {"index", "the package's root module: documentation that maps the library, no behavior"},
    {"bench-harness",
     "the benchmark harness of spec/07 §8, a skeleton its scenarios fill; traced when spec/07 joins the sources"}
  ],
  rules: [
    %{class: "type", kinds: [:type]},
    %{class: "index", kinds: [:module], name: ~r/\AMacaw\.Live\z/},
    %{
      class: "bench-harness",
      kinds: [:module],
      name: ~r/\A(Macaw\.Live\.Bench|Mix\.Tasks\.MacawLive\.Bench)\z/
    },
    %{
      class: "bench-harness",
      kinds: [:function],
      parent: ~r/\A(Macaw\.Live\.Bench|Mix\.Tasks\.MacawLive\.Bench)\z/
    }
  ],
  issues: [
    command: ["glab", "issue", "view", "{n}", "--repo", "{project}", "-F", "json"],
    state: "state",
    project: "dco-tek/macaw/macaw_live"
  ]
]
