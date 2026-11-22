defmodule Broodwar.Ingestion.MatchIngestTest do
  use Broodwar.DataCase

  alias Broodwar.Ingestion.MatchIngest
  alias Broodwar.Matches.Game
  alias Broodwar.Matches.Match
  alias Broodwar.Players.Identity
  alias Broodwar.Players.Player
  alias Broodwar.Tournaments.Tournament

  @dir Path.expand("../../fixtures/liquipedia", __DIR__)
  @asl17 "AfreecaTV/StarCraft League Remastered/17"
  @asl6 "AfreecaTV/StarCraft League Remastered/6"

  defp ingest(file, title, rev) do
    {:ok, summary} = MatchIngest.ingest_wikitext(title, rev, File.read!(Path.join(@dir, file)))
    summary
  end

  test "ingest_wikitext/3 stores series, games, players and provenance" do
    summary = ingest("asl_s17_rev542482.wiki", @asl17, 542_482)

    assert summary.upserted == 57
    assert summary.games == 100
    assert summary.failed == []
    assert Repo.aggregate(Match, :count) == 57
    assert Repo.aggregate(Game, :count) == 100

    final = Repo.get_by!(Match, source_page: @asl17, source_match_id: "ASL17R08PO_R3M1")
    assert final.source == "liquipedia"
    assert final.source_revision_id == 542_482
    assert final.best_of == 7

    assert %Tournament{name: "ASL Season 17", season: 17} =
             Repo.get!(Tournament, final.tournament_id)

    hero = Repo.get!(Player, final.player_a_id)
    assert hero.name == "hero"
    assert hero.liquipedia_page == "hero"
  end

  test "ingest_wikitext/3 is idempotent" do
    ingest("asl_s17_rev542482.wiki", @asl17, 542_482)

    counts =
      {Repo.aggregate(Match, :count), Repo.aggregate(Game, :count),
       Repo.aggregate(Player, :count)}

    summary = ingest("asl_s17_rev542482.wiki", @asl17, 542_483)

    assert summary.upserted == 57

    assert counts ==
             {Repo.aggregate(Match, :count), Repo.aggregate(Game, :count),
              Repo.aggregate(Player, :count)}

    assert Repo.all(from m in Match, select: m.source_revision_id, distinct: true) == [542_483]
  end

  test "ingest_wikitext/3 deletes series removed from the page" do
    ingest("asl_s17_rev542482.wiki", @asl17, 1)

    text = """
    {{Matchlist|id=ASL17R24GA
    |M1={{Match|date=2024-02-26|opponent1={{1Opponent|Light}}|opponent2={{1Opponent|ZeLoT}}|map1={{Map|map=Radeon|winner=1}}}}
    }}
    """

    {:ok, summary} = MatchIngest.ingest_wikitext(@asl17, 2, text)
    assert summary.deleted == 56
    assert Repo.aggregate(Match, :count) == 1
  end

  test "ingest_wikitext/3 stores walkovers without games" do
    ingest("asl_s6_rev538330.wiki", @asl6, 538_330)

    wo = Repo.get_by!(Match, source_page: @asl6, source_match_id: "fndC08cTEd_M1")
    assert wo.walkover
    assert Repo.all(from g in Game, where: g.match_id == ^wo.id) == []
    assert Repo.get!(Player, wo.winner_id).name == "Sharp"
  end

  test "ingest_wikitext/3 links to an existing player by case-insensitive page alias" do
    {:ok, snow} =
      Repo.insert(
        Player.changeset(%Player{}, %{name: "Snow", race: "P", liquipedia_page: "Snow"})
      )

    Identity.add_alias(snow, "Snow", "liquipedia")

    ingest("asl_s17_rev542482.wiki", @asl17, 1)

    # The page links "SnOw"; no duplicate player is created.
    assert Repo.all(from p in Player, where: fragment("lower(?)", p.name) == "snow") == [
             Repo.get!(Player, snow.id)
           ]

    assert Repo.exists?(
             from m in Match, where: m.player_a_id == ^snow.id or m.player_b_id == ^snow.id
           )
  end

  test "ingest_wikitext/3 reports an ambiguous player and keeps the rest of the page" do
    # Two unlinked players share the alias "Light".
    for name <- ["Light", "Light (2)"] do
      {:ok, p} = Repo.insert(Player.changeset(%Player{}, %{name: name}))
      Identity.add_alias(p, "Light", "profile")
    end

    summary = ingest("asl_s17_rev542482.wiki", @asl17, 1)

    light_series = summary.failed |> Enum.map(& &1.key)
    assert "ASL17R24GA_M1" in light_series
    assert Enum.all?(summary.failed, &(&1.reason =~ "ambiguous player Light"))
    assert summary.upserted == 57 - length(summary.failed)
    assert summary.upserted > 40
  end

  test "fill_missing_races/1 prefers the player page over the race another page stated first" do
    old = """
    {{Infobox league|name=2000 Hanaro OSL|sdate=2000-02-16}}
    {{Matchlist|id=OLD
    |M1={{Match|opponent1={{SoloOpponent|name=Soulkey|race=t}}|opponent2={{SoloOpponent|name=Grrrr|race=p}}|map1={{Map|map=X|winner=2}}}}
    }}
    """

    {:ok, _} = MatchIngest.ingest_wikitext("2000 Hanaro OSL", 1, old)
    ingest("asl_s17_rev542482.wiki", @asl17, 1)

    fetch = fn titles ->
      {:ok,
       titles |> Enum.filter(&(&1 == "Soulkey")) |> Map.new(&{&1, "{{Infobox player|race=z}}"})}
    end

    assert {:ok, 1} = MatchIngest.fill_missing_races(fetch: fetch)
    assert Repo.get_by!(Player, liquipedia_page: "Soulkey").race == "Z"

    # The profile race is the one played most, not the first one seen.
    assert Repo.get_by!(Player, name: "Grrrr").race == "P"

    # The race the old page states for its own series stays.
    assert Repo.get_by!(Match, source_match_id: "OLD_M1").race_a == "T"

    final = Repo.get_by!(Match, source_match_id: "ASL17R08PO_R3M1")
    assert final.race_b == "Z"
  end

  test "fill_missing_races/1 sets races from player pages and backfills games" do
    ingest("asl_s17_rev542482.wiki", @asl17, 1)

    fetch = fn titles ->
      send(self(), {:fetched, length(titles)})

      {:ok,
       titles
       |> Enum.filter(&(&1 in ["hero", "Soulkey"]))
       |> Map.new(&{&1, "{{Infobox player\n|id=#{&1}\n|race=z\n}}\nBio"})}
    end

    assert {:ok, 2} = MatchIngest.fill_missing_races(fetch: fetch)
    # 28 players without a race fit in one batched request.
    assert_received {:fetched, n} when n <= 50
    refute_received {:fetched, _}

    final = Repo.get_by!(Match, source_match_id: "ASL17R08PO_R3M1")
    assert {final.race_a, final.race_b} == {"Z", "Z"}

    assert Repo.all(from g in Game, where: g.match_id == ^final.id, select: g.race_a)
           |> Enum.uniq() == ["Z"]
  end

  describe "ingest_page/2 with result sub-pages" do
    @overview """
    {{tabs static|name1=Overview|link1=2007 Daum OSL|name2=Ro16|link2=2007 Daum OSL/Ro16|name3=Gone|link3=2007 Daum OSL/Gone|name4=Stats|link4=2007 Daum OSL/Tournament Statistics|name5=Other|link5=2007 EVER OSL}}
    {{Infobox league|name=2007 Daum OSL|sdate=2007-05-04}}
    {{Bracket|id=BR
    |R1M1={{Match|opponent1={{1Opponent|GGPlay}}|opponent2={{1Opponent|Iris}}|map1={{Map|map=X|winner=1}}}}
    }}
    """

    @ro16 """
    {{Matchlist|id=GA
    |M1={{Match|opponent1={{1Opponent|GGPlay}}|opponent2={{1Opponent|Stork}}|map1={{Map|map=X|winner=1}}}}
    }}
    {{Bracket|id=BR
    |R1M1={{Match|opponent1={{1Opponent|GGPlay}}|opponent2={{1Opponent|Iris}}|map1={{Map|map=X|winner=1}}}}
    }}
    """

    # Stands in for Liquipedia.resolve_titles/1: every title exists as written.
    defp same_titles(titles), do: {:ok, Map.new(titles, &{&1, &1})}

    defp fetch(pages) do
      fn title ->
        send(self(), {:fetched, title})

        case pages[title] do
          nil -> {:error, :page_not_found}
          text -> {:ok, %{title: title, revision_id: 7, content: text}}
        end
      end
    end

    test "ingests linked result sub-pages under the overview's tournament" do
      pages = %{"2007 Daum OSL" => @overview, "2007 Daum OSL/Ro16" => @ro16}

      assert {:ok, [overview, ro16]} =
               MatchIngest.ingest_page("2007 Daum OSL",
                 fetch: fetch(pages),
                 resolve_titles: &same_titles/1
               )

      assert overview.page == "2007 Daum OSL"
      assert overview.subpages == ["2007 Daum OSL/Ro16", "2007 Daum OSL/Gone"]
      assert ro16.page == "2007 Daum OSL/Ro16"

      # Missing sub-pages are skipped; statistics tabs and other tournaments are never fetched.
      assert_received {:fetched, "2007 Daum OSL/Gone"}
      refute_received {:fetched, "2007 Daum OSL/Tournament Statistics"}
      refute_received {:fetched, "2007 EVER OSL"}

      assert [tournament] = Repo.all(Tournament)
      matches = Repo.all(Match)
      assert length(matches) == 2
      assert Enum.all?(matches, &(&1.tournament_id == tournament.id))

      sub = Enum.find(matches, &(&1.source_page == "2007 Daum OSL/Ro16"))
      assert sub.source_match_id == "GA_M1"
      assert sub.played_at == ~U[2007-05-04 00:00:00Z]
      assert sub.date_precision == "tournament"
    end

    test "does not store a bracket again when a sub-page repeats it" do
      pages = %{"2007 Daum OSL" => @overview, "2007 Daum OSL/Ro16" => @ro16}

      {:ok, _} =
        MatchIngest.ingest_page("2007 Daum OSL",
          fetch: fetch(pages),
          resolve_titles: &same_titles/1
        )

      {:ok, _} =
        MatchIngest.ingest_page("2007 Daum OSL",
          fetch: fetch(pages),
          resolve_titles: &same_titles/1
        )

      assert [%{source_page: "2007 Daum OSL"}] =
               Repo.all(from m in Match, where: m.source_match_id == "BR_R1M1")

      assert Repo.aggregate(Match, :count) == 2
    end

    test "ingests transcluded result pages even outside the page's own prefix" do
      overview = """
      {{Infobox league|name=2007 EVER OSL|sdate=2007-09-01}}
      {{:EVER2007_OSL/Ro16}}
      {{:Template:Something}}
      """

      pages = %{"2007 EVER OSL" => overview, "EVER2007 OSL/Ro16" => @ro16}

      assert {:ok, [main, sub]} =
               MatchIngest.ingest_page("2007 EVER OSL",
                 fetch: fetch(pages),
                 resolve_titles: &same_titles/1
               )

      assert main.subpages == ["EVER2007 OSL/Ro16"]
      assert sub.upserted == 2
      assert [tournament] = Repo.all(Tournament)
      assert Enum.all?(Repo.all(Match), &(&1.tournament_id == tournament.id))
    end

    test "ingests tab sub-pages that still use the page's old, shorter title" do
      overview = """
      {{tabs static|name1=Overview|link1=2010 Korean Air OSL|name2=Bracket|link2=2010 Korean Air OSL/Elimination Bracket}}
      {{Infobox league|name=Korean Air OSL|sdate=2010-02-03}}
      """

      pages = %{
        "2010 Korean Air OSL Season 1" => overview,
        "2010 Korean Air OSL/Elimination Bracket" => @ro16
      }

      assert {:ok, [main, _sub]} =
               MatchIngest.ingest_page("2010 Korean Air OSL Season 1",
                 fetch: fetch(pages),
                 resolve_titles: &same_titles/1
               )

      assert main.subpages == ["2010 Korean Air OSL/Elimination Bracket"]
    end

    test "ingests tab sub-pages filed under a different old title" do
      overview = """
      {{tabs static|name1=Overview|link1=2009_Batoo_OSL|name2=Bracket|link2=2009_Batoo_OSL/Elimination_Bracket|name3=Other|link3=2008 Incruit OSL/Elimination Bracket}}
      {{Infobox league|name=Batoo OSL|sdate=2008-12-01}}
      """

      {:ok, summary} = MatchIngest.ingest_wikitext("2008-2009 Batoo OSL", 1, overview)
      assert summary.subpages == ["2009 Batoo OSL/Elimination Bracket"]
    end

    test "does not follow tabs to sibling seasons" do
      overview = """
      {{tabs static|name1=21|link1=ASL/21|name2=22|link2=ASL/22|name3=Wild Card|link3=ASL/22/Qualifier}}
      {{Infobox league|name=ASL Season 22|sdate=2026-08-17}}
      """

      {:ok, summary} = MatchIngest.ingest_wikitext("ASL/22", 1, overview)
      assert summary.subpages == ["ASL/22/Qualifier"]
    end

    test "keeps players whose pages differ only by case apart" do
      old = """
      {{Infobox league|name=2000 Hanaro OSL|sdate=2000-02-16}}
      {{Matchlist|id=OLD
      |M1={{Match|opponent1={{SoloOpponent|name=SoulKey|race=t}}|opponent2={{SoloOpponent|name=Grrrr|race=p}}|map1={{Map|map=X|winner=2}}}}
      }}
      """

      new = """
      {{Infobox league|name=ASL Season 22|sdate=2026-08-17}}
      {{Matchlist|id=NEW
      |M1={{Match|opponent1={{1Opponent|Soulkey}}|opponent2={{1Opponent|soma}}|map1={{Map|map=X|winner=1}}}}
      |M2={{Match|opponent1={{1Opponent|SoulKey (Zerg)}}|opponent2={{1Opponent|soma}}|map1={{Map|map=X|winner=1}}}}
      }}
      """

      # "SoulKey (Zerg)" redirects to "Soulkey"; "soma" has no page.
      resolve = fn titles ->
        {:ok,
         titles
         |> Enum.reject(&(&1 == "soma"))
         |> Map.new(&{&1, if(&1 == "SoulKey (Zerg)", do: "Soulkey", else: &1)})}
      end

      pages = %{"2000 Hanaro OSL" => old, "ASL/22" => new}
      opts = [fetch: fetch(pages), resolve_titles: resolve]
      {:ok, _} = MatchIngest.ingest_page("2000 Hanaro OSL", opts)
      {:ok, [summary]} = MatchIngest.ingest_page("ASL/22", opts)
      assert summary.failed == []

      terran = Repo.get_by!(Player, liquipedia_page: "SoulKey")
      zerg = Repo.get_by!(Player, liquipedia_page: "Soulkey")
      assert terran.id != zerg.id
      assert Repo.aggregate(from(m in Match, where: m.player_a_id == ^zerg.id), :count) == 2
      assert Repo.aggregate(from(m in Match, where: m.player_a_id == ^terran.id), :count) == 1
    end

    test "returns the error when titles cannot be resolved" do
      pages = %{"2007 Daum OSL" => @overview}
      resolve = fn _titles -> {:error, {:rate_limited, 60}} end

      assert {:error, {:rate_limited, 60}} =
               MatchIngest.ingest_page("2007 Daum OSL",
                 fetch: fetch(pages),
                 resolve_titles: resolve
               )
    end

    test "stops on a fetch error other than a missing sub-page" do
      fetch = fn
        "2007 Daum OSL" -> {:ok, %{title: "2007 Daum OSL", revision_id: 7, content: @overview}}
        _ -> {:error, {:rate_limited, 60}}
      end

      assert {:error, {:rate_limited, 60}} =
               MatchIngest.ingest_page("2007 Daum OSL",
                 fetch: fetch,
                 resolve_titles: &same_titles/1
               )
    end
  end
end
