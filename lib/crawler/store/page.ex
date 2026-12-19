defmodule Crawler.Store.Page do
  @moduledoc """
  Struct representing a crawled page's URL, body, options, and metadata.

  `fetch_tag` is the reference role of the fetch that first registered the URL.
  Registrations that are not fetches leave it `nil`.

  `picture_type` is the content type of a fetch that is not a document. It stays
  `nil` until that response identifies itself. Document fetches leave it `nil`.
  """

  defstruct [
    :url,
    :body,
    :opts,
    :processed,
    :analysis,
    :interpretation,
    :source_revision,
    :target_handle,
    :alias_owner,
    :storage_revision,
    :credit,
    fetch_tag: nil,
    picture_type: nil
  ]
end
