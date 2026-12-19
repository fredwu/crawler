defmodule Crawler.Scraper do
  @moduledoc """
  Default no-op scraper implementing `Crawler.Scraper.Spec`.
  """

  defmodule Spec do
    @moduledoc """
    Behaviour for defining a page scraper.
    """

    alias Crawler.Store.Page

    @type url :: String.t()
    @type body :: String.t()
    @type opts :: map
    @type page :: %Page{url: url, body: body, opts: opts}

    @callback scrape(page) :: {:ok, page}
  end

  alias Crawler.Store.Page

  @behaviour __MODULE__.Spec

  @doc """
  Returns `{:ok, page}` unchanged.
  """
  def scrape(%Page{url: _url, body: _body, opts: _opts} = page), do: {:ok, page}
end
