defmodule Crawler.Mixfile do
  use Mix.Project

  @source_url "https://github.com/fredwu/crawler"
  @version "1.6.0"

  def project do
    [
      app: :crawler,
      version: @version,
      elixir: "~> 1.17",
      elixirc_paths: elixirc_paths(Mix.env()),
      package: package(),
      name: "Crawler",
      description: "A high performance web crawler in Elixir.",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      docs: docs(),
      aliases: [publish: ["hex.publish", &git_tag/1]],
      dialyzer: [
        flags: [:error_handling, :underspecs]
      ]
    ]
  end

  def application do
    [
      mod: {Crawler, []},
      extra_applications: [:logger],
      env: [
        default_modules: %{
          url_filter: Crawler.Fetcher.UrlFilter,
          retrier: Crawler.Fetcher.Retrier,
          modifier: Crawler.Fetcher.Modifier,
          scraper: Crawler.Scraper,
          parser: Crawler.Parser
        }
      ]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "examples", "test/support"]
  defp elixirc_paths(:dev), do: ["lib", "examples"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:req, "~> 0.7.5"},
      # `Crawler.HTTP.PooledRequest` uses hidden modules, so each new minor version needs a test.
      {:finch, ">= 0.22.0 and < 0.26.0"},
      {:floki, "~> 0.38", only: [:dev, :test]},
      {:unicode_idna, "~> 0.2.0"},
      {:opq, "~> 4.0 and >= 4.0.5"},
      {:jason, "~> 1.4"},
      {:recode, "~> 0.9", only: :dev, runtime: false},
      {:ex_doc, "~> 0.40", only: :dev, runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:plug, "~> 1.20.4", only: :test}
    ]
  end

  defp package do
    [
      maintainers: ["Fred Wu"],
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url}
    ]
  end

  defp git_tag(_args) do
    {_, 0} = System.cmd("git", ["tag", "v" <> Mix.Project.config()[:version]])
    {_, 0} = System.cmd("git", ["push"])
    {_, 0} = System.cmd("git", ["push", "--tags"])
  end

  defp docs do
    [
      extras: [
        "README.md": [title: "Overview"],
        "guides/running-crawls.md": [title: "Running Crawls"],
        "guides/options-and-limits.md": [title: "Options and Limits"],
        "guides/archives-and-snapshots.md": [title: "Archives and Snapshots"],
        "guides/crawl-policy.md": [title: "Crawl Policy and Security"],
        "guides/custom-modules.md": [title: "Custom Modules"],
        "guides/development.md": [title: "Development"],
        "CHANGELOG.md": [title: "Changelog"],
        "LICENSE.md": [title: "License"]
      ],
      groups_for_extras: [
        Guides: ~r/guides\/.*/
      ],
      groups_for_modules: [
        Core: [
          Crawler,
          Crawler.Options,
          Crawler.Store,
          Crawler.Store.Page,
          Crawler.Dispatcher.Worker
        ],
        "HTTP and Fetching": [
          Crawler.HTTP,
          Crawler.Fetcher,
          Crawler.Fetcher.UrlFilter,
          Crawler.Fetcher.UrlFilter.Spec,
          Crawler.Fetcher.Retrier,
          Crawler.Fetcher.Retrier.Spec,
          Crawler.Fetcher.Retryable,
          Crawler.Fetcher.Modifier,
          Crawler.Fetcher.Modifier.Spec
        ],
        "Parsing and Analysis": [
          Crawler.Parser,
          Crawler.Parser.Spec,
          Crawler.Scraper,
          Crawler.Scraper.Spec,
          Crawler.Analysis,
          Crawler.Charset
        ],
        "Archives and Links": [
          Crawler.Snapper,
          Crawler.Linker
        ]
      ],
      main: "readme",
      source_url: @source_url,
      source_ref: "v#{@version}",
      formatters: ["html"],
      before_closing_body_tag: &before_closing_body_tag/1
    ]
  end

  # HexDocs does not draw Mermaid diagrams by itself.
  defp before_closing_body_tag(:html) do
    """
    <script defer src="https://cdn.jsdelivr.net/npm/mermaid@11.17.2/dist/mermaid.min.js" integrity="sha384-EOXBFmc3gx5mb+vn0vPvvGqACToJD24hhacX5Yx+8NUUQrHIle/Qi5Bg9o3zKwW2" crossorigin="anonymous"></script>
    <script>
      window.addEventListener("exdoc:loaded", () => {
        if (!window.mermaid) return;

        mermaid.initialize({
          startOnLoad: false,
          theme: document.body.classList.contains("dark") ? "dark" : "default"
        });

        document.querySelectorAll("pre code.mermaid").forEach((code, index) => {
          const pre = code.parentElement;

          mermaid.render(`mermaid-graph-${index}`, code.textContent).then(({svg}) => {
            const graph = document.createElement("div");
            graph.innerHTML = svg;
            pre.replaceWith(graph);
          });
        });
      });
    </script>
    """
  end

  defp before_closing_body_tag(_formatter), do: ""
end
