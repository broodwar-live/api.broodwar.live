defmodule Broodwar.Ingestion.Liquipedia do
  @moduledoc """
  Client for the Liquipedia MediaWiki API.

  Fetches StarCraft: Brood War tournament, player, and match data
  from Liquipedia's public MediaWiki API.

  Follows the Liquipedia API terms: a descriptive User-Agent, gzip, and
  pacing through `Broodwar.Ingestion.LiquipediaThrottle` (1 request / 2 s,
  `action=parse` 1 / 30 s, node-wide). Requests are never retried
  automatically; a 403/429 means we are being limited and callers must stop.

  Content is CC-BY-SA 3.0; store the page and revision with anything
  derived from it (see `get_page_revision/1`).
  """

  alias Broodwar.Ingestion.LiquipediaThrottle

  @base_url "https://liquipedia.net/starcraft/api.php"
  @wiki_url "https://liquipedia.net/starcraft/"
  @user_agent "broodwar.live-bot/1.0 (https://broodwar.live; contact via github.com/broodwar-live)"

  @doc "Public URL of a wiki page."
  @spec page_url(String.t()) :: String.t()
  def page_url(title), do: @wiki_url <> URI.encode(String.replace(title, " ", "_"))

  @doc "Permanent URL of a specific page revision."
  @spec revision_url(integer()) :: String.t()
  def revision_url(revision_id), do: @wiki_url <> "index.php?oldid=#{revision_id}"

  @doc """
  Fetches a page's current wikitext with its revision id, following
  redirects. Returns `{:ok, %{title, revision_id, content}}` where `title`
  is the canonical page title.
  """
  @spec get_page_revision(String.t()) ::
          {:ok, %{title: String.t(), revision_id: integer(), content: String.t()}}
          | {:error, term()}
  def get_page_revision(title) do
    params = %{
      action: "query",
      titles: title,
      prop: "revisions",
      rvprop: "content|ids",
      rvslots: "main",
      redirects: 1,
      format: "json"
    }

    with {:ok, %{"query" => %{"pages" => pages}}} <- api_request(params) do
      case pages |> Map.values() |> List.first() do
        %{
          "title" => canonical,
          "revisions" => [%{"revid" => revid, "slots" => %{"main" => %{"*" => content}}} | _]
        } ->
          {:ok, %{title: canonical, revision_id: revid, content: content}}

        _ ->
          {:error, :page_not_found}
      end
    end
  end

  @doc """
  Fetches raw wikitext content for a page.
  """
  def get_page(title) do
    params = %{
      action: "query",
      titles: title,
      prop: "revisions",
      rvprop: "content",
      rvslots: "main",
      format: "json"
    }

    case api_request(params) do
      {:ok, %{"query" => %{"pages" => pages}}} ->
        page = pages |> Map.values() |> List.first()

        case page do
          %{"revisions" => [%{"slots" => %{"main" => %{"*" => content}}} | _]} ->
            {:ok, content}

          _ ->
            {:error, :page_not_found}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Fetches the current wikitext of up to 50 pages in ONE request (the
  MediaWiki limit for `titles`). Returns `{:ok, %{requested_title =>
  content}}`; missing pages are left out. Redirects are followed.
  """
  @spec get_pages([String.t()]) :: {:ok, %{String.t() => String.t()}} | {:error, term()}
  def get_pages(titles) when length(titles) in 1..50 do
    params = %{
      action: "query",
      titles: Enum.join(titles, "|"),
      prop: "revisions",
      rvprop: "content",
      rvslots: "main",
      redirects: 1,
      format: "json"
    }

    with {:ok, %{"query" => query}} <- api_request(params) do
      renames =
        Map.new((query["normalized"] || []) ++ (query["redirects"] || []), fn r ->
          {r["from"], r["to"]}
        end)

      contents =
        for {_id, %{"title" => title, "revisions" => [rev | _]}} <- query["pages"] || %{},
            into: %{},
            do: {title, get_in(rev, ["slots", "main", "*"])}

      found =
        titles
        |> Enum.map(&{&1, contents[follow(&1, renames, 3)]})
        |> Enum.filter(fn {_title, content} -> is_binary(content) end)
        |> Map.new()

      {:ok, found}
    end
  end

  @doc """
  Resolves page titles to their canonical titles (normalisation and
  redirects followed), 1 to 50 per request, without fetching content.
  Returns `{:ok, %{requested_title => canonical_title}}`; titles with no
  page are left out.

  Titles are case-sensitive after the first letter: `SoulKey` and `Soulkey`
  are different pages, and different players.
  """
  @spec resolve_titles([String.t()]) :: {:ok, %{String.t() => String.t()}} | {:error, term()}
  def resolve_titles(titles) when length(titles) in 1..50 do
    params = %{action: "query", titles: Enum.join(titles, "|"), redirects: 1, format: "json"}

    with {:ok, %{"query" => query}} <- api_request(params) do
      renames =
        Map.new((query["normalized"] || []) ++ (query["redirects"] || []), fn r ->
          {r["from"], r["to"]}
        end)

      existing =
        for {_id, %{"title" => title} = page} <- query["pages"] || %{},
            not Map.has_key?(page, "missing") and not Map.has_key?(page, "invalid"),
            into: MapSet.new(),
            do: title

      found =
        for title <- titles,
            canonical = follow(title, renames, 3),
            MapSet.member?(existing, canonical),
            into: %{},
            do: {title, canonical}

      {:ok, found}
    end
  end

  defp follow(title, _renames, 0), do: title

  defp follow(title, renames, hops) do
    case renames[title] do
      nil -> title
      next -> follow(next, renames, hops - 1)
    end
  end

  @doc """
  Fetches parsed HTML for a page (throttled to 1 req/30s). Prefer
  `get_page_revision/1`; parse is expensive for Liquipedia.
  """
  def get_parsed_page(title) do
    params = %{
      action: "parse",
      page: title,
      format: "json",
      prop: "text|sections"
    }

    case api_request(params) do
      {:ok, %{"parse" => data}} -> {:ok, data}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Lists pages in a category. Returns a list of page titles.
  """
  def list_category(category, opts \\ []) do
    limit = Keyword.get(opts, :limit, 50)

    params = %{
      action: "query",
      list: "categorymembers",
      cmtitle: "Category:#{category}",
      cmlimit: limit,
      format: "json"
    }

    case api_request(params) do
      {:ok, %{"query" => %{"categorymembers" => members}}} ->
        {:ok, Enum.map(members, & &1["title"])}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Fetches a tournament page and parses the Infobox league template.
  Returns a map of tournament metadata.
  """
  def fetch_tournament(page_title) do
    with {:ok, wikitext} <- get_page(page_title) do
      info = parse_infobox_league(wikitext)
      matches = parse_all_matches(wikitext)
      {:ok, Map.put(info, :matches, matches)}
    end
  end

  @doc """
  Fetches a list of all ASL season pages.
  """
  def fetch_asl_seasons do
    with {:ok, wikitext} <- get_page("AfreecaTV_StarCraft_League") do
      # Parse season links from the series overview page
      {:ok, parse_season_links(wikitext, "AfreecaTV")}
    end
  end

  # -- Wikitext Parsing --

  @doc false
  def parse_infobox_league(wikitext) do
    case extract_template(wikitext, "Infobox league") do
      nil ->
        %{}

      template_content ->
        fields = parse_template_fields(template_content)

        placements = extract_bracket_placements(wikitext)

        %{
          name: fields["name"],
          series: fields["series"],
          abbreviation: fields["abbreviation"],
          organizer: fields["organizer"],
          type: fields["type"],
          prize_pool: fields["prizepool"],
          prize_pool_usd: parse_prize_usd(fields["prizepool"]),
          local_currency: fields["localcurrency"],
          country: fields["country"],
          city: fields["city"],
          start_date: fields["sdate"],
          end_date: fields["edate"],
          format: fields["format"],
          edition: fields["edition"],
          player_count: parse_int(fields["player_number"]),
          terran_count: parse_int(fields["terran_number"]),
          protoss_count: parse_int(fields["protoss_number"]),
          zerg_count: parse_int(fields["zerg_number"]),
          tier: fields["liquipediatier"],
          first_place: placements[:first] || clean_player_name(fields["idfirst"]),
          first_place_race: fields["racefirst"],
          second_place: placements[:second] || clean_player_name(fields["idsecond"]),
          second_place_race: fields["racesecond"],
          third_place: clean_player_name(fields["idthird"]),
          fourth_place: clean_player_name(fields["idfourth"]),
          maps:
            1..7
            |> Enum.map(fn i -> fields["map#{i}"] end)
            |> Enum.reject(&(&1 in [nil, ""])),
          previous: fields["previous"],
          next: fields["next"],
          participants: extract_participants(wikitext),
          raw_fields: fields
        }
    end
  end

  @doc """
  Extracts all matches from a tournament wikitext page.
  Returns a list of match maps with opponents, map results, dates, and context.
  """
  def parse_all_matches(wikitext) do
    # Split the wikitext into lines for context tracking
    # Find each {{Match block and parse it
    extract_match_blocks(wikitext)
    |> Enum.map(fn {context, block} ->
      fields = parse_template_fields(block)

      opponent1 = extract_opponent(fields["opponent1"])
      opponent2 = extract_opponent(fields["opponent2"])

      maps =
        1..9
        |> Enum.map(fn i -> parse_map_result(fields["map#{i}"]) end)
        |> Enum.reject(&is_nil/1)

      p1_wins = Enum.count(maps, fn m -> m.winner == 1 end)
      p2_wins = Enum.count(maps, fn m -> m.winner == 2 end)

      winner =
        cond do
          p1_wins > p2_wins -> opponent1
          p2_wins > p1_wins -> opponent2
          true -> nil
        end

      %{
        context: context,
        date: clean_date(fields["date"]),
        best_of: parse_int(fields["bestof"]),
        opponent1: opponent1,
        opponent2: opponent2,
        score: "#{p1_wins}-#{p2_wins}",
        winner: winner,
        maps: maps,
        vod: fields["vod"]
      }
    end)
    |> Enum.reject(fn m -> is_nil(m.opponent1) or is_nil(m.opponent2) end)
  end

  defp extract_match_blocks(wikitext) do
    {matches, _ctx} =
      wikitext
      |> String.split("\n")
      |> Enum.reduce({[], %{section: nil, round: nil}}, fn line, {acc, ctx} ->
        trimmed = String.trim(line)
        ctx = update_match_context(ctx, trimmed)
        {accumulate_match_line(acc, ctx, line, trimmed), ctx}
      end)

    Enum.reverse(matches)
  end

  # Track the current section (===Group A===, Matchlist titles) and round
  # (R1M1header=Quarterfinals) so each match knows where it was played.
  defp update_match_context(ctx, trimmed) do
    ctx
    |> put_context_match(:section, ~r/^===+\s*(.+?)\s*===+$/, trimmed)
    |> put_context_match(:section, ~r/\{\{Matchlist\|.*?title=([^|}]+)/, trimmed)
    |> put_context_match(:round, ~r/\|(?:M\d+header|R\d+M\d+header)=(.+)$/, trimmed)
  end

  defp put_context_match(ctx, key, regex, trimmed) do
    case Regex.run(regex, trimmed) do
      [_, value] -> Map.put(ctx, key, String.trim(value))
      _ -> ctx
    end
  end

  defp accumulate_match_line(acc, ctx, line, trimmed) do
    cond do
      String.contains?(trimmed, "={{Match") ->
        context = [ctx.section, ctx.round] |> Enum.reject(&is_nil/1) |> Enum.join(" — ")
        [{context, ""} | acc]

      acc == [] ->
        acc

      true ->
        [{context, block} | rest] = acc

        # Drop empty/incomplete blocks once they close.
        if String.starts_with?(trimmed, "}}") and not String.contains?(block, "opponent1") do
          rest
        else
          [{context, block <> "\n" <> line} | rest]
        end
    end
  end

  defp clean_date(nil), do: nil

  defp clean_date(date_str) do
    # Extract YYYY-MM-DD from strings like "2024-04-01 19:15 {{Abbr/KST}}"
    case Regex.run(~r/(\d{4}-\d{2}-\d{2})/, date_str) do
      [_, date] -> date
      _ -> date_str
    end
  end

  @doc false
  def extract_bracket_placements(wikitext) do
    # The highest round number in the bracket is the final.
    max_round =
      ~r/\|R(\d+)M1=\{\{Match/
      |> Regex.scan(wikitext)
      |> Enum.map(fn [_, r] -> String.to_integer(r) end)
      |> Enum.max(fn -> 0 end)

    with true <- max_round > 0,
         [_, rest] <- String.split(wikitext, "|R#{max_round}M1={{Match", parts: 2) do
      # Take content until the next bracket marker or end of bracket.
      rest
      |> String.split(~r/\n\|R\d+M\d+=|\n\}\}\n/, parts: 2)
      |> List.first("")
      |> final_placements()
    else
      _ -> %{}
    end
  end

  defp final_placements(match_block) do
    opponents = Regex.scan(~r/\{\{1Opponent\|([^}|]+)/, match_block)

    map_wins =
      ~r/\{\{Map\|winner=(\d)/
      |> Regex.scan(match_block)
      |> Enum.map(fn [_, w] -> String.to_integer(w) end)

    case opponents do
      [[_, p1], [_, p2] | _] ->
        p1_wins = Enum.count(map_wins, &(&1 == 1))
        p2_wins = Enum.count(map_wins, &(&1 == 2))

        if p1_wins >= p2_wins do
          %{first: String.trim(p1), second: String.trim(p2)}
        else
          %{first: String.trim(p2), second: String.trim(p1)}
        end

      _ ->
        %{}
    end
  end

  @doc false
  def extract_participants(wikitext) do
    Regex.scan(~r/\{\{1Opponent\|([^}|]+)/, wikitext)
    |> Enum.map(fn [_, name] -> String.trim(name) end)
    |> Enum.uniq()
  end

  # -- Template extraction helpers --

  defp extract_template(wikitext, template_name) do
    # Match the opening of the template, then find balanced braces
    pattern = ~r/\{\{#{Regex.escape(template_name)}\s*\n/i

    case Regex.run(pattern, wikitext, return: :index) do
      [{start, len}] ->
        rest = String.slice(wikitext, (start + len)..-1//1)
        find_balanced_end(rest, 1, "")

      _ ->
        nil
    end
  end

  defp find_balanced_end(<<"}}", _rest::binary>>, 1, acc), do: acc

  defp find_balanced_end(<<"}}", rest::binary>>, depth, acc),
    do: find_balanced_end(rest, depth - 1, acc <> "}}")

  defp find_balanced_end(<<"{{", rest::binary>>, depth, acc),
    do: find_balanced_end(rest, depth + 1, acc <> "{{")

  defp find_balanced_end(<<c::utf8, rest::binary>>, depth, acc),
    do: find_balanced_end(rest, depth, acc <> <<c::utf8>>)

  defp find_balanced_end("", _depth, acc), do: acc

  defp parse_template_fields(content) do
    content
    |> String.split("\n")
    |> Enum.reduce(%{}, fn line, acc ->
      case Regex.run(~r/^\s*\|([^=]+)=(.*)$/, String.trim(line)) do
        [_, key, value] ->
          Map.put(acc, String.trim(key), String.trim(value))

        _ ->
          acc
      end
    end)
  end

  defp extract_opponent(nil), do: nil

  defp extract_opponent(text) do
    case Regex.run(~r/\{\{1Opponent\|([^}|]+)/, text) do
      [_, name] -> String.trim(name)
      _ -> clean_player_name(text)
    end
  end

  defp parse_map_result(nil), do: nil

  defp parse_map_result(text) do
    case Regex.run(~r/\{\{Map\|.*?winner=(\d).*?map=([^}|]+)/, text) do
      [_, winner, map_name] ->
        %{winner: String.to_integer(winner), map: String.trim(map_name)}

      _ ->
        nil
    end
  end

  defp clean_player_name(nil), do: nil

  defp clean_player_name(text) do
    text
    |> String.replace(~r/\[\[.*?\|/, "")
    |> String.replace(~r/[\[\]]/, "")
    # Strip leftover template fields like |racefirst=t |flagfirst=kr
    |> String.replace(~r/\|[a-z]+=\S*/i, "")
    |> String.trim()
    |> case do
      "" -> nil
      name -> name
    end
  end

  defp parse_int(nil), do: nil
  defp parse_int(""), do: nil

  defp parse_int(str) do
    case Integer.parse(String.trim(str)) do
      {n, _} -> n
      :error -> nil
    end
  end

  defp parse_prize_usd(nil), do: nil

  defp parse_prize_usd(text) do
    case Regex.run(~r/\$[\s]*([\d,]+)/, text) do
      [_, amount] -> amount |> String.replace(",", "") |> parse_int()
      _ -> nil
    end
  end

  defp parse_season_links(wikitext, series_prefix) do
    Regex.scan(~r/\[\[(#{Regex.escape(series_prefix)}[^\]]+)\]\]/, wikitext)
    |> Enum.map(fn [_, link] -> link |> String.split("|") |> List.first() end)
    |> Enum.uniq()
  end

  # -- HTTP --

  defp api_request(params) do
    LiquipediaThrottle.wait(if params[:action] == "parse", do: :parse, else: :query)

    case Req.get(@base_url,
           params: params,
           headers: [
             {"user-agent", @user_agent},
             {"accept-encoding", "gzip"}
           ],
           retry: false,
           decode_body: :json
         ) do
      {:ok, %Req.Response{status: 200, body: body}} when is_map(body) ->
        {:ok, body}

      {:ok, %Req.Response{status: status}} when status in [403, 429] ->
        {:error, {:rate_limited, status}}

      {:ok, %Req.Response{status: status}} ->
        {:error, {:http_error, status}}

      {:error, reason} ->
        {:error, reason}
    end
  end
end
