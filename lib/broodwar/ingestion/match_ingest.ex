defmodule Broodwar.Ingestion.MatchIngest do
  @moduledoc """
  Ingests series and games from one Liquipedia tournament page.

  Idempotent: series are upserted on `(source_page, source_match_id)` and
  their games are replaced, so re-running a page reflects the current
  revision. Series that disappeared from the page are deleted. Each series
  is written in its own transaction; a failure (e.g. an ambiguous player)
  is reported and the rest of the page still goes in.

  Ratings are not touched here: callers run `Broodwar.Ratings.recompute/0`
  after a batch of pages.
  """
  import Ecto.Query
  require Logger

  alias Broodwar.Ingestion.Liquipedia
  alias Broodwar.Ingestion.Match2
  alias Broodwar.Ingestion.Wikitext
  alias Broodwar.Maps.Map, as: GameMap
  alias Broodwar.Matches.Game
  alias Broodwar.Matches.Match
  alias Broodwar.Players.Identity
  alias Broodwar.Players.Player
  alias Broodwar.Repo
  alias Broodwar.Tournaments.Tournament

  @type summary :: %{
          page: String.t(),
          revision_id: integer(),
          matches_found: non_neg_integer(),
          upserted: non_neg_integer(),
          games: non_neg_integer(),
          walkovers: non_neg_integer(),
          deleted: non_neg_integer(),
          skipped: [map()],
          failed: [map()],
          transclusions: [String.t()],
          subpages: [String.t()],
          start_date: Date.t() | nil
        }

  # Sub-pages linked from the tab bar that never hold results.
  @non_result_tabs ["statistics", "maps", "vods", "information"]

  @doc """
  Fetches `title` from Liquipedia and ingests it, followed by the result
  pages it transcludes or links from its tab bar (older OSL/MSL seasons
  keep every round on its own page). Returns one summary per page, the
  overview first.

  Sub-page series belong to the overview's tournament and keep the
  sub-page as their source. A sub-page that does not exist is skipped; any
  other fetch error stops the page, as it would for the overview.
  """
  @spec ingest_page(String.t(), keyword()) :: {:ok, [summary()]} | {:error, term()}
  def ingest_page(title, opts \\ []) do
    fetch = Keyword.get(opts, :fetch, &Liquipedia.get_page_revision/1)
    titles = [resolve_titles: Keyword.get(opts, :resolve_titles, &Liquipedia.resolve_titles/1)]

    with {:ok, page} <- fetch.(title),
         {:ok, summary} <- ingest_wikitext(page.title, page.revision_id, page.content, titles) do
      parent = [tournament_page: page.title, start_date: summary.start_date] ++ titles

      summary.subpages
      |> Enum.reduce_while({:ok, [summary]}, &ingest_subpage(&1, &2, fetch, parent))
      |> case do
        {:ok, summaries} -> {:ok, Enum.reverse(summaries)}
        error -> error
      end
    end
  end

  defp ingest_subpage(title, {:ok, acc}, fetch, parent) do
    case fetch.(title) do
      {:ok, p} ->
        case ingest_wikitext(p.title, p.revision_id, p.content, parent) do
          {:ok, summary} -> {:cont, {:ok, [summary | acc]}}
          {:error, reason} -> {:halt, {:error, reason}}
        end

      {:error, :page_not_found} ->
        {:cont, {:ok, acc}}

      {:error, reason} ->
        {:halt, {:error, reason}}
    end
  end

  @doc """
  Ingests already-fetched wikitext (used by tests and `ingest_page/2`).

  For a sub-page pass `tournament_page:` (the overview page that owns the
  tournament) and `start_date:` (its infobox start date, the last-resort
  date for undated series).

  `resolve_titles:` is a function like `Liquipedia.resolve_titles/1`. When
  given, every opponent's page is resolved to its canonical Liquipedia
  title first and players are matched on it exactly; its failure is the
  only error this function returns. Without it (tests, offline use)
  players are matched on the case-insensitive alias key.
  """
  @spec ingest_wikitext(String.t(), integer(), String.t(), keyword()) ::
          {:ok, summary()} | {:error, term()}
  def ingest_wikitext(title, revision_id, wikitext, opts \\ []) do
    parsed = Match2.parse_page(wikitext, start_date: opts[:start_date])

    with {:ok, canonical} <- canonical_pages(parsed.matches, opts[:resolve_titles]) do
      store(title, revision_id, parsed, canonical, opts)
    end
  end

  # %{page as written => canonical title}, for pages that exist on Liquipedia.
  defp canonical_pages(_matches, nil), do: {:ok, %{}}

  defp canonical_pages(matches, resolve) do
    pages =
      matches
      |> Enum.flat_map(&[&1.opponent1.page, &1.opponent2.page])
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.uniq()

    # A title that already is some player's page is canonical by definition.
    known =
      Repo.all(from p in Player, where: p.liquipedia_page in ^pages, select: p.liquipedia_page)

    seed = Map.new(known, &{&1, &1})

    (pages -- known)
    |> Enum.chunk_every(50)
    |> Enum.reduce_while({:ok, seed}, fn chunk, {:ok, acc} ->
      case resolve.(chunk) do
        {:ok, found} -> {:cont, {:ok, Map.merge(acc, found)}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp store(title, revision_id, parsed, canonical, opts) do
    tournament = ensure_tournament(opts[:tournament_page] || title, parsed.infobox)

    source = %{
      page: title,
      revision_id: revision_id,
      tournament_id: tournament && tournament.id,
      canonical: canonical
    }

    parsed = drop_duplicates(parsed, title, tournament)

    results = Enum.map(parsed.matches, &{&1, upsert(&1, source)})

    ok = for {m, {:ok, games}} <- results, do: {m, games}
    failed = for {m, {:error, reason}} <- results, do: %{key: m.key, reason: describe(reason)}

    # Keys that are still on the page (including failed and skipped ones)
    # stay; anything else from this page is gone upstream.
    keep = Enum.map(parsed.matches, & &1.key) ++ Enum.map(parsed.skipped, & &1.key)

    {deleted, _} =
      Repo.delete_all(
        from m in Match, where: m.source_page == ^title and m.source_match_id not in ^keep
      )

    Broodwar.Cache.invalidate_all()

    {:ok,
     %{
       page: title,
       revision_id: revision_id,
       matches_found: length(parsed.matches) + length(parsed.skipped),
       upserted: length(ok),
       games: ok |> Enum.map(&elem(&1, 1)) |> Enum.sum(),
       walkovers: Enum.count(ok, fn {m, _} -> m.walkover end),
       deleted: deleted,
       skipped: Enum.map(parsed.skipped, &%{key: &1.key, reason: describe(&1.reason)}),
       failed: failed,
       transclusions: parsed.transclusions,
       subpages: result_subpages(title, parsed.tabs, parsed.transclusions),
       start_date: parsed.infobox[:start_date]
     }}
  end

  # The part of `tab` below this page, or nil if it belongs elsewhere.
  #
  # Renamed pages keep tab links under their old title ("2009 Batoo OSL/…"
  # on "2008-2009 Batoo OSL"), with the old title itself as the overview
  # tab. So a top-level page also owns the sub-pages of any overview title
  # in its own tab bar. A season page under a series ("ASL/22") does not:
  # its bar may list sibling seasons.
  defp own_subpage(tab, own, prefix, overviews) do
    if String.starts_with?(tab, prefix),
      do: String.replace_prefix(tab, prefix, ""),
      else: renamed_subpage(tab, own, overviews)
  end

  defp renamed_subpage(tab, own, overviews) do
    with [base, rest] <- String.split(tab, "/", parts: 2),
         false <- String.contains?(own, "/"),
         true <- base in overviews do
      rest
    else
      _ -> nil
    end
  end

  # A bracket shown on the overview and again on a sub-page has the same
  # Match2 ids on both. Keep the copy that was ingested first.
  defp drop_duplicates(parsed, _title, nil), do: parsed

  defp drop_duplicates(parsed, title, tournament) do
    elsewhere =
      Repo.all(
        from m in Match,
          where: m.tournament_id == ^tournament.id and m.source_page != ^title,
          select: m.source_match_id
      )
      |> MapSet.new()

    %{
      parsed
      | matches: Enum.reject(parsed.matches, &MapSet.member?(elsewhere, &1.key)),
        skipped: Enum.reject(parsed.skipped, &MapSet.member?(elsewhere, &1.key))
    }
  end

  # Pages that hold this tournament's results: tab links below this page
  # (minus the ones that only hold statistics) and every page transcluded
  # into it, whose content is literally part of this page.
  defp result_subpages(title, tabs, transclusions) do
    own = String.downcase(title)
    prefix = own <> "/"

    overviews = tabs |> Enum.map(&String.downcase/1) |> Enum.reject(&String.contains?(&1, "/"))

    linked =
      Enum.filter(tabs, fn tab ->
        tab = String.downcase(tab)

        case own_subpage(tab, own, prefix, overviews) do
          nil -> false
          rest -> not Enum.any?(@non_result_tabs, &String.contains?(rest, &1))
        end
      end)

    transcluded =
      transclusions
      |> Enum.map(&(&1 |> String.replace("_", " ") |> String.trim()))
      |> Enum.reject(&(String.contains?(&1, ":") or String.downcase(&1) == own))

    Enum.uniq_by(linked ++ transcluded, &String.downcase/1)
  end

  @doc """
  Fills in the races that pages left out. Modern Match2 pages omit races
  (Liquipedia resolves them from player data), so series and games from
  them are stored without one.

  For every Liquipedia player with such a series or game, the `race=` field
  of the player's own page is fetched (50 pages per request) and becomes
  the player's race, replacing whatever the first page that mentioned the
  name happened to state: an old page can use the same ID for a different
  player of another race. The player's race then fills the gaps. Races a
  page states for a series are never touched.

  Returns `{:ok, looked_up_player_count}`.
  """
  @spec fill_missing_races(keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def fill_missing_races(opts \\ []) do
    fetch = Keyword.get(opts, :fetch, &Liquipedia.get_pages/1)

    players =
      Repo.all(
        from p in Player,
          where: not is_nil(p.liquipedia_page),
          where:
            p.id in subquery(from m in Match, where: is_nil(m.race_a), select: m.player_a_id) or
              p.id in subquery(from m in Match, where: is_nil(m.race_b), select: m.player_b_id) or
              p.id in subquery(from g in Game, where: is_nil(g.race_a), select: g.player_a_id) or
              p.id in subquery(from g in Game, where: is_nil(g.race_b), select: g.player_b_id),
          order_by: p.id
      )

    result =
      players
      |> Enum.chunk_every(50)
      |> Enum.reduce_while({:ok, 0}, fn chunk, {:ok, n} ->
        case fetch.(Enum.map(chunk, & &1.liquipedia_page)) do
          {:ok, pages} -> {:cont, {:ok, n + apply_races(chunk, pages)}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)

    settle_player_races()
    result
  end

  # A player's profile race is the one they play most across their series,
  # not the one the first page that mentioned them happened to state.
  defp settle_player_races do
    Repo.query!("""
    UPDATE players SET race = (
      SELECT r FROM (
        SELECT race_a AS r FROM matches WHERE player_a_id = players.id AND race_a IS NOT NULL
        UNION ALL
        SELECT race_b FROM matches WHERE player_b_id = players.id AND race_b IS NOT NULL
      ) GROUP BY r ORDER BY count(*) DESC, r LIMIT 1
    )
    WHERE id IN (SELECT player_a_id FROM matches WHERE race_a IS NOT NULL
                 UNION SELECT player_b_id FROM matches WHERE race_b IS NOT NULL)
    """)
  end

  defp apply_races(players, pages) do
    Enum.each(players, &apply_race(&1, pages[&1.liquipedia_page]))
    Enum.count(players, &(pages[&1.liquipedia_page] != nil))
  end

  defp apply_race(player, page) do
    page_race = page && infobox_race(page)
    race = if page_race in ~w(T P Z R), do: page_race, else: player.race
    if race, do: set_race(player, race)
  end

  defp set_race(player, race) do
    Repo.transaction(fn ->
      if race != player.race do
        Repo.update_all(where(Player, id: ^player.id), set: [race: race])
      end

      backfill(Match, player.id, race)
      backfill(Game, player.id, race)
    end)
  end

  defp backfill(schema, player_id, race) do
    Repo.update_all(from(r in schema, where: r.player_a_id == ^player_id and is_nil(r.race_a)),
      set: [race_a: race]
    )

    Repo.update_all(from(r in schema, where: r.player_b_id == ^player_id and is_nil(r.race_b)),
      set: [race_b: race]
    )
  end

  defp infobox_race(wikitext) do
    wikitext
    |> Wikitext.strip_comments()
    |> Wikitext.templates()
    |> Enum.find(&(String.downcase(&1.name) == "infobox player"))
    |> case do
      nil -> nil
      t -> Match2.race(Wikitext.get_any(t, ["race"]) || "")
    end
  end

  # -- Series --

  # A transaction that reads and then writes fails at once with "Database
  # busy" if another connection (Oban) wrote in between; no busy timeout
  # covers that case. The series is simply tried again.
  @busy_retries 3

  defp upsert(m, source, attempt \\ 1) do
    case do_upsert(m, source) do
      {:error, "Database busy" <> _} when attempt < @busy_retries ->
        Process.sleep(200 * attempt)
        upsert(m, source, attempt + 1)

      result ->
        result
    end
  end

  defp do_upsert(m, source) do
    Repo.transaction(fn ->
      with {:ok, pa} <- resolve(m.opponent1, source.canonical),
           {:ok, pb} <- resolve(m.opponent2, source.canonical),
           :ok <- distinct_players(pa, pb),
           {:ok, match} <- write_match(m, source, pa, pb) do
        write_games(match, m, source, pa, pb)
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  rescue
    e ->
      Logger.warning("[MatchIngest] #{m.key}: #{Exception.message(e)}")
      {:error, Exception.message(e)}
  end

  defp resolve(opponent, canonical) do
    {opponent, opts} =
      case canonical[opponent.page] do
        nil -> {opponent, []}
        page -> {%{opponent | page: page}, [exact: true]}
      end

    case Identity.resolve_liquipedia(opponent, [race: opponent.race] ++ opts) do
      {:ok, player} -> {:ok, player}
      {:error, reason} -> {:error, {:player, opponent.page, reason}}
    end
  end

  defp distinct_players(%{id: id}, %{id: id}), do: {:error, :same_player}
  defp distinct_players(_pa, _pb), do: :ok

  defp write_match(m, source, pa, pb) do
    attrs = %{
      tournament_id: source.tournament_id,
      stage: m.stage,
      round: m.round,
      player_a_id: pa.id,
      player_b_id: pb.id,
      winner_id: if(m.winner == 1, do: pa.id, else: pb.id),
      # Only what the page states. Pages that omit races are filled in by
      # fill_missing_races/1 from the players' own Liquipedia pages.
      race_a: m.opponent1.race,
      race_b: m.opponent2.race,
      score_a: m.score1,
      score_b: m.score2,
      best_of: m.best_of,
      walkover: m.walkover,
      played_at: m.played_at,
      date_precision: m.date_precision,
      source: "liquipedia",
      source_page: source.page,
      source_match_id: m.key,
      source_revision_id: source.revision_id,
      page_order: m.order
    }

    (Repo.get_by(Match, source_page: source.page, source_match_id: m.key) || %Match{})
    |> Match.changeset(attrs)
    |> Repo.insert_or_update()
  end

  defp write_games(match, m, source, pa, pb) do
    Repo.delete_all(from g in Game, where: g.match_id == ^match.id)
    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

    rows =
      Enum.map(m.games, fn g ->
        map = g.map && ensure_map(g.map)

        %{
          match_id: match.id,
          game_number: g.number,
          map_id: map && map.id,
          map_name: g.map,
          player_a_id: pa.id,
          player_b_id: pb.id,
          winner_id: if(g.winner == 1, do: pa.id, else: pb.id),
          race_a: g.race1 || match.race_a,
          race_b: g.race2 || match.race_b,
          played_at: match.played_at,
          inferred: g.inferred,
          source: "liquipedia",
          source_page: source.page,
          page_order: m.order,
          inserted_at: now,
          updated_at: now
        }
      end)

    {count, _} = Repo.insert_all(Game, rows)
    count
  end

  defp ensure_map(name) do
    Repo.one(
      from m in GameMap, where: fragment("lower(?)", m.name) == ^String.downcase(name), limit: 1
    ) ||
      Repo.insert!(GameMap.changeset(%GameMap{}, %{name: name}),
        on_conflict: :nothing,
        conflict_target: :name
      )
      |> case do
        %GameMap{id: nil} -> Repo.get_by!(GameMap, name: name)
        map -> map
      end
  end

  # -- Tournament --

  defp ensure_tournament(title, infobox) do
    variants = [title, String.replace(title, " ", "_")]

    Repo.one(from t in Tournament, where: t.liquipedia_page in ^variants, limit: 1) ||
      create_tournament(title, infobox)
  end

  defp create_tournament(title, infobox) do
    season = parse_int(infobox[:edition])
    short_name = infobox[:abbreviation]

    attrs = %{
      name: infobox[:name] || title,
      short_name: short_name,
      season: season,
      year: infobox[:start_date] && infobox[:start_date].year,
      liquipedia_page: title
    }

    case Repo.insert(Tournament.changeset(%Tournament{}, attrs)) do
      {:ok, t} ->
        t

      # (short_name, season) already exists, e.g. created by TournamentSync
      # under a different page spelling.
      {:error, _} ->
        Repo.one(
          from t in Tournament,
            where: t.short_name == ^short_name and t.season == ^season,
            limit: 1
        )
    end
  end

  defp parse_int(nil), do: nil

  defp parse_int(s) do
    case Integer.parse(s) do
      {n, _} -> n
      :error -> nil
    end
  end

  defp describe({:player, page, {:ambiguous, players}}),
    do:
      "ambiguous player #{page}: candidates #{Enum.map_join(players, ", ", &"#{&1.name} (##{&1.id})")}"

  defp describe({:player, page, reason}), do: "player #{page}: #{inspect(reason)}"
  defp describe(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp describe(reason) when is_binary(reason), do: reason
  defp describe(reason), do: inspect(reason)
end
