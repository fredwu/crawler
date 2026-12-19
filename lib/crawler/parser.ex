defmodule Crawler.Parser do
  @moduledoc """
  Parses pages and calls a link handler to handle the detected links.

  Text input must be decoded UTF-8. For standalone calls, decode raw response
  bytes with [`Crawler.Charset.decode/2`](https://github.com/fredwu/crawler/blob/master/lib/crawler/charset.ex#L11) first. Managed callers must use
  [`Crawler.Charset.decode_result/3`](https://github.com/fredwu/crawler/blob/master/lib/crawler/charset.ex#L16), then pass the decoded source and its returned
  continuing allocation budget to `Crawler.Analysis.analyze/3`. Keep the same
  ledger through preparation, binding, and rendering. These facades do not
  implicitly decode input or reset the managed budget.
  """

  alias Crawler.Analysis
  alias Crawler.Export.Producer
  alias Crawler.Parser.CssSheets
  alias Crawler.Parser.Guarder
  alias Crawler.Parser.Prepared
  alias Crawler.Sitemap

  require Logger

  defmodule Spec do
    @moduledoc """
    Spec for defining a parser.
    """

    alias Crawler.Store.Page

    @type url :: String.t()
    @type body :: String.t()
    @type opts :: map
    @type page :: %Page{url: url, body: body, opts: opts}

    @callback parse(page) :: {:ok, page} | {:error, term}
    @callback parse({:error, term}) :: :ok
  end

  @behaviour __MODULE__.Spec

  @doc """
  Parses the links and returns the page.

  Discovered links are sent to `Crawler.Dispatcher`. The scraper module in
  `page.opts[:scraper]` receives the page after link discovery. Its
  `scrape/1` result is returned. A tagged Sitemap ingestion error is returned
  without calling the scraper.

  A custom parser can use `parse_links/3` with its own link handler. Crawled
  data is also available asynchronously; see the
  [README](https://github.com/fredwu/crawler#usage).

  ## Examples

      iex> {:ok, page} = Parser.parse(%Page{
      iex>   body: "Body",
      iex>   opts: %{scraper: Crawler.Scraper, html_tag: "a", content_type: "text/html"}
      iex> })
      iex> page.body
      "Body"

      iex> {:ok, page} = Parser.parse(%Page{
      iex>   body: "<a href='http://parser/1'>Link</a>",
      iex>   opts: %{scraper: Crawler.Scraper, html_tag: "a", content_type: "text/html"}
      iex> })
      iex> page.body
      "<a href='http://parser/1'>Link</a>"

      iex> {:ok, page} = Parser.parse(%Page{
      iex>   body: "<a name='hello'>Link</a>",
      iex>   opts: %{scraper: Crawler.Scraper, html_tag: "a", content_type: "text/html"}
      iex> })
      iex> page.body
      "<a name='hello'>Link</a>"

      iex> {:ok, page} = Parser.parse(%Page{
      iex>   body: "<a href='http://parser/2' target='_blank'>Link</a>",
      iex>   opts: %{scraper: Crawler.Scraper, html_tag: "a", content_type: "text/html"}
      iex> })
      iex> page.body
      "<a href='http://parser/2' target='_blank'>Link</a>"

      iex> {:ok, page} = Parser.parse(%Page{
      iex>   body: "<a href='parser/2'>Link</a>",
      iex>   opts: %{scraper: Crawler.Scraper, html_tag: "a", content_type: "text/html", referrer_url: "http://hello"}
      iex> })
      iex> page.body
      "<a href='parser/2'>Link</a>"

      iex> {:ok, page} = Parser.parse(%Page{
      iex>   body: "<a href='../parser/2'>Link</a>",
      iex>   opts: %{scraper: Crawler.Scraper, html_tag: "a", content_type: "text/html", referrer_url: "http://hello"}
      iex> })
      iex> page.body
      "<a href='../parser/2'>Link</a>"

      iex> {:ok, page} = Parser.parse(%Page{
      iex>   body: image_file(),
      iex>   opts: %{scraper: Crawler.Scraper, html_tag: "img", content_type: "image/png"}
      iex> })
      iex> page.body
      "\#{image_file()}"
  """
  def parse(input)

  def parse({:warn, reason}), do: Logger.debug(fn -> "#{inspect(reason)}" end)
  def parse({:error, _reason}), do: Logger.error("Crawl failed")

  def parse(%{opts: opts} = page) do
    with {:ok, prepared} <- page_preparation(page),
         {:ok, prepared, credit, control?} <- ingest_page(prepared, Map.get(page, :credit)),
         :ok <- Producer.discover(prepared, credit, control?) do
      opts = if control?, do: control_options(opts), else: opts
      previous = page
      page = %{page | opts: opts}

      page =
        if is_struct(page, Crawler.Store.Page) and is_map(credit) do
          updated = %{
            page
            | interpretation: prepared,
              analysis: prepared.analysis,
              credit: credit
          }

          Crawler.Execution.advance_funded_page(previous, updated)
        else
          page
        end

      scraped = opts[:scraper].scrape(page)
      if control?, do: control_page(scraped), else: scraped
    end
  end

  # A scraper can return other options, but not change what the document is.
  defp control_page({:ok, %Crawler.Store.Page{} = page}), do: {:ok, control_page(page)}

  defp control_page(%Crawler.Store.Page{opts: opts} = page),
    do: %{page | opts: control_options(opts || %{})}

  defp control_page(other), do: other

  defp control_options(opts), do: Map.merge(opts, %{count_page: false, control_document: true})

  defp ingest_page(prepared, %{} = credit), do: Sitemap.ingest_prepared(prepared, credit)

  defp ingest_page(prepared, credit) do
    case Sitemap.ingest(prepared.opts, prepared.source) do
      result when is_boolean(result) -> {:ok, prepared, credit, result}
      error -> error
    end
  end

  @doc """
  Discovers references and calls the handler with the existing element tuples.

  The `body` must be decoded UTF-8. Invalid UTF-8 in supported text returns
  `{:error, :invalid_utf8}`.

  Returns handler results grouped by source element. Unsupported response roles
  return an empty list. Invalid or limited supported analysis returns a tagged
  error, so managed callers can settle that outcome.
  """
  def parse_links(body, opts, handler) do
    with {:ok, prepared} <- prepare_for_parse(body, opts), do: emit(prepared, handler)
  end

  @doc false
  def prepare(%Analysis{} = analysis, opts, css_context) do
    opts = Prepared.source_options(analysis, opts)

    if parseable?(opts) do
      with {:ok, groups} <- stylesheet_groups(analysis, opts) do
        Prepared.do_prepare_collection(analysis, opts, css_context, groups)
      end
    else
      {:ok, Prepared.opaque(Prepared.original_source(analysis), opts, analysis)}
    end
  end

  @doc false
  def prepare_for_parse(source_or_analysis, opts) do
    if parseable?(opts) do
      with {:ok, analysis, opts} <- lexical_analysis(source_or_analysis, opts),
           opts <- Prepared.source_options(analysis, opts),
           {:ok, groups} <- stylesheet_groups(analysis, opts),
           {:ok, context} <- stylesheet_context(groups, opts) do
        Prepared.do_prepare_collection(analysis, opts, context, groups)
      end
    else
      {:ok, Prepared.opaque(Prepared.original_source(source_or_analysis), opts)}
    end
  end

  @doc false
  defdelegate prepare_collection(analysis, opts, css_context, css_collection), to: Prepared

  @doc false
  defdelegate emit(prepared, handler), to: Prepared

  @doc false
  defdelegate emit_bound(prepared, handler, observer), to: Prepared

  @doc false
  defdelegate opaque(source, opts, analysis \\ nil), to: Prepared

  defp page_preparation(%{body: body, opts: opts} = page) do
    case Map.get(page, :interpretation) do
      %Prepared{source: ^body} = prepared ->
        current = Prepared.source_options(prepared.analysis, opts)

        if Prepared.preparation_key(current) == prepared.context_key,
          do: {:ok, %{prepared | opts: current}},
          else: prepare_for_parse(prepared.analysis || body, opts)

      _other ->
        prepare_for_parse(Map.get(page, :analysis) || body, opts)
    end
  end

  defp lexical_analysis(%Analysis{mode: {:javascript, cached_goal}} = analysis, opts) do
    goal = opts[:javascript_goal] || :module

    if goal == cached_goal,
      do: {:ok, analysis, opts},
      else: lexical_analysis(Prepared.original_source(analysis), opts)
  end

  defp lexical_analysis(%Analysis{} = analysis, opts), do: {:ok, analysis, opts}

  defp lexical_analysis(source, opts) do
    opts = if is_nil(opts[:generation]), do: opts, else: Crawler.Limits.validate!(opts)

    options =
      if is_nil(opts[:generation]),
        do: opts,
        else: Map.merge(opts, Map.new(Crawler.Limits.analysis(opts)))

    with {:ok, analysis} <- Analysis.analyze(source, options), do: {:ok, analysis, opts}
  end

  defp stylesheet_groups(analysis, opts) do
    if is_nil(opts[:generation]),
      do: {:ok, nil},
      else: Analysis.css_groups_result(analysis, opts)
  end

  defp stylesheet_context(nil, _opts), do: {:ok, %{}}
  defp stylesheet_context(%{groups: []}, _opts), do: {:ok, %{}}

  defp stylesheet_context(%{groups: groups}, opts),
    do: CssSheets.resolve_groups(opts, groups)

  defp parseable?(opts) do
    opts[:fetch_kind] in [:manifest, :speculation_rules, :source_map] or Guarder.pass?(opts)
  end
end
