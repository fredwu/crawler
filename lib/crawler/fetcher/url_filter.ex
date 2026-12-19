defmodule Crawler.Fetcher.UrlFilter do
  @moduledoc """
  Default URL filter.

  Ordinary navigation stays on the seed site. Scripts, stylesheets, images,
  fonts, and other subresources may be fetched from another host. A custom
  `:url_filter` module replaces this decision.
  """

  alias Crawler.Site

  @navigation [nil, "a", "area", "meta"]

  defmodule Spec do
    @moduledoc """
    Defines a URL filter, called before each request and redirect.

    Return `{:ok, true}` to allow a URL or `{:ok, false}` to reject it with a
    policy warning. Return `{:error, reason}` when filtering fails. The initial
    URL's error is returned unchanged by the fetcher and worker. The default
    parser logs a fixed error message without the reason.
    """

    @type url :: String.t()
    @type opts :: map

    @callback filter(url, opts) :: {:ok, boolean} | {:error, term}
  end

  @behaviour __MODULE__.Spec

  @doc """
  Whether to pass through a given URL.

  Returns `{:ok, true}` to let the URL through, or `{:ok, false}` to reject it.
  Links, image maps, and meta refresh stay on the seed site; one leading `www`
  label is ignored, and `http` on port 80 matches `https` on port 443.
  """
  def filter(url, opts) do
    site = opts[:site]
    tag = opts[:reference_tag]

    if is_nil(site) or tag not in @navigation or Site.same_site?(site, url) do
      {:ok, true}
    else
      {:ok, false}
    end
  end
end
