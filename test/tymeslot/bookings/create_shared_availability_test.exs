defmodule Tymeslot.Bookings.CreateSharedAvailabilityTest do
  @moduledoc """
  Booking a host together with other Tymeslot users named in the link
  (`?with=`): they are re-checked on submit and added as guests.

  Every calendar answers empty, so these tests pin the schedule,
  hosted-booking and guest rules without a calendar provider in the way.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :bookings

  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Tymeslot.Bookings.Create
  alias Tymeslot.BookingSeries
  alias Tymeslot.Meetings.Guests
  alias Tymeslot.Profiles
  alias Tymeslot.Profiles.ProfileSchema
  alias Tymeslot.Repo
  alias Tymeslot.Security.RateLimiter

  @afternoon %{is_available: true, start_time: ~T[13:00:00], end_time: ~T[17:00:00]}

  setup do
    # No calendar integration to write to: the booking still persists, which is
    # all these tests look at.
    Mox.stub(Tymeslot.CalendarMock, :get_booking_integration_info, fn _context ->
      {:error, :no_integration}
    end)

    Mox.stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _user_id, _from, _to ->
      {:ok, []}
    end)

    %{user: host} =
      create_always_bookable_profile(profile: %{username: "marco"}, timezone: "Etc/UTC")

    meeting_type = insert(:meeting_type, user: host, allow_guests: true, duration_minutes: 30)

    %{user: michael} =
      create_bookable_profile(
        profile: %{username: "michael"},
        days: Enum.to_list(1..7),
        hours: @afternoon
      )

    insert(:calendar_integration, user: michael)
    insert(:meeting_type, user: michael)

    %{host: host, michael: michael, meeting_type: meeting_type, date: next_bookable_weekday()}
  end

  defp params(ctx, time, extra \\ %{}) do
    Map.merge(
      %{
        date: ctx.date,
        time: time,
        duration: "30min",
        user_timezone: "Etc/UTC",
        organizer_user_id: ctx.host.id,
        meeting_type_id: ctx.meeting_type.id,
        shared_availability_usernames: ["michael"]
      },
      extra
    )
  end

  @form %{"name" => "Booker", "email" => "booker@example.com"}

  test "books a time the named user is free for and invites them as a guest", ctx do
    assert {:ok, meeting} =
             Create.execute(
               params(ctx, "14:00", %{guest_emails: ["friend@example.com"]}),
               @form
             )

    # Guests of one booking are inserted within the same second, so the order
    # they are listed in is not defined; that named users come first is pinned
    # by `SharedAvailability.merge_guest_emails/2`'s own test.
    emails = meeting.id |> Guests.list_for_meeting() |> Enum.map(& &1.email) |> Enum.sort()
    assert emails == Enum.sort([ctx.michael.email, "friend@example.com"])
  end

  test "writes a named user's guest emails in their own language, not the booker's", ctx do
    ctx.michael |> Changeset.change(locale: "de") |> Repo.update!()

    assert {:ok, meeting} =
             Create.execute(
               params(ctx, "14:00", %{
                 guest_emails: ["friend@example.com"],
                 attendee_locale: "pl"
               }),
               @form
             )

    assert meeting.attendee_locale == "pl"
    guests = meeting.id |> Guests.list_for_meeting() |> Map.new(&{&1.email, &1})

    michael_profile =
      ProfileSchema |> Repo.get_by!(user_id: ctx.michael.id) |> Repo.preload(:user)

    assert %{locale: "de", name: name, timezone: timezone} = guests[ctx.michael.email]
    assert name == Profiles.display_name(michael_profile)
    assert timezone == michael_profile.timezone

    # A guest the booker typed in still follows the booker.
    assert %{locale: nil, name: nil, timezone: nil} = guests["friend@example.com"]
  end

  test "refuses a time outside the named user's working hours", ctx do
    assert {:error, :slot_taken} =
             Create.execute(params(ctx, "10:00"), @form)
  end

  test "refuses a time the named user hosts a booking in", ctx do
    start = DateTime.new!(ctx.date, ~T[14:00:00], "Etc/UTC")

    insert(:meeting,
      organizer_user_id: ctx.michael.id,
      start_time: start,
      end_time: DateTime.add(start, 60, :minute),
      status: "confirmed"
    )

    assert {:error, :slot_taken} =
             Create.execute(params(ctx, "14:00"), @form)
  end

  test "charges the named user's invitation to the host's sending budget", ctx do
    before = RateLimiter.remaining(:sending_budget_new, ctx.host.id)

    assert {:ok, _meeting} =
             Create.execute(
               params(ctx, "14:00", %{guest_emails: ["friend@example.com"]}),
               @form
             )

    assert RateLimiter.remaining(:sending_budget_new, ctx.host.id) == before - 2
  end

  test "refuses to invite the named user on a spent sending budget", ctx do
    :ok = RateLimiter.consume(:sending_budget_new, ctx.host.id, 30)

    assert {:error, :guests_over_sending_limit} = Create.execute(params(ctx, "14:00"), @form)
  end

  test "keeps the named user beyond the meeting type's guest limit", ctx do
    limited =
      insert(:meeting_type,
        user: ctx.host,
        allow_guests: true,
        max_guests_per_booking: 1,
        duration_minutes: 30
      )

    assert {:ok, meeting} =
             Create.execute(
               params(ctx, "14:00", %{
                 meeting_type_id: limited.id,
                 guest_emails: ["friend@example.com", "other@example.com"]
               }),
               @form
             )

    emails = meeting.id |> Guests.list_for_meeting() |> Enum.map(& &1.email) |> Enum.sort()
    assert emails == Enum.sort([ctx.michael.email, "friend@example.com"])
  end

  test "invites the named user on a type that asks for a number of guests", ctx do
    by_number =
      insert(:meeting_type,
        user: ctx.host,
        allow_guests: true,
        guest_mode: :number,
        duration_minutes: 30
      )

    assert {:ok, meeting} =
             Create.execute(
               params(ctx, "14:00", %{
                 meeting_type_id: by_number.id,
                 guest_count: 2,
                 guest_emails: ["friend@example.com"]
               }),
               @form
             )

    assert meeting.unnamed_guests == 2
    assert [%{email: email}] = Guests.list_for_meeting(meeting.id)
    assert email == ctx.michael.email
  end

  test "refuses the booking when the named user's calendar cannot be read", ctx do
    michael_id = ctx.michael.id

    Mox.stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn
      ^michael_id, _from, _to -> {:error, :timeout}
      _user_id, _from, _to -> {:ok, []}
    end)

    assert {:error, :availability_unverifiable} = Create.execute(params(ctx, "14:00"), @form)
  end

  test "reads the named user's calendar on the UTC day the time falls on", ctx do
    # 03:00 in Auckland is the afternoon of the previous day in UTC.
    timezone = "Pacific/Auckland"
    start = DateTime.new!(ctx.date, ~T[03:00:00], timezone)
    utc_start = DateTime.shift_zone!(start, "Etc/UTC")
    michael_id = ctx.michael.id
    assert Date.before?(DateTime.to_date(utc_start), ctx.date)

    Mox.stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn
      ^michael_id, from, to ->
        if DateTime.to_date(utc_start) in Date.range(from, to),
          do:
            {:ok,
             [
               %{
                 uid: "busy",
                 start_time: utc_start,
                 end_time: DateTime.add(utc_start, 30, :minute)
               }
             ]},
          else: {:ok, []}

      _user_id, _from, _to ->
        {:ok, []}
    end)

    assert {:error, :slot_taken} =
             Create.execute(params(ctx, "03:00", %{user_timezone: timezone}), @form)
  end

  describe "a type booked as a series" do
    setup ctx do
      attrs = [
        user: ctx.host,
        allow_guests: true,
        duration_minutes: 30,
        series_mode: :recurring,
        series_frequency: :weekly,
        series_interval: 1,
        series_min_occurrences: 2,
        series_max_occurrences: 12
      ]

      %{series_attrs: attrs}
    end

    test "is refused, since a series takes no guests", ctx do
      type = insert(:meeting_type, ctx.series_attrs)
      first_start = DateTime.new!(ctx.date, ~T[14:00:00], "Etc/UTC")

      assert {:error, :guests_not_allowed_on_series} =
               BookingSeries.book(
                 %{
                   duration: 30,
                   user_timezone: "Etc/UTC",
                   organizer_user_id: ctx.host.id,
                   meeting_type_id: type.id,
                   shared_availability_usernames: ["michael"],
                   series: %{mode: :recurring, first_start: first_start, count: 2}
                 },
                 Map.put(@form, "message", "")
               )
    end

    test "still books a single session where the host allows one", ctx do
      type = insert(:meeting_type, [{:series_required, false} | ctx.series_attrs])

      assert {:ok, meeting} =
               Create.execute(params(ctx, "14:00", %{meeting_type_id: type.id}), @form)

      assert [%{email: email}] = Guests.list_for_meeting(meeting.id)
      assert email == ctx.michael.email
    end
  end

  test "refuses a meeting type that does not allow guests", ctx do
    no_guests = insert(:meeting_type, user: ctx.host, allow_guests: false, duration_minutes: 30)

    assert {:error, :booking_failed} =
             Create.execute(
               params(ctx, "14:00", %{meeting_type_id: no_guests.id}),
               @form
             )
  end

  test "refuses a group type, whose seats are booked without the named users", ctx do
    group =
      insert(:meeting_type,
        user: ctx.host,
        allow_guests: true,
        max_participants: 5,
        duration_minutes: 30
      )

    assert {:error, :booking_failed} =
             Create.execute(
               params(ctx, "14:00", %{meeting_type_id: group.id}),
               @form
             )
  end

  test "refuses a named user who can no longer be booked", ctx do
    assert {:error, :booking_failed} =
             Create.execute(
               params(ctx, "14:00", %{shared_availability_usernames: ["nobody"]}),
               @form
             )
  end

  test "leaves a booking without named users on the host's rules alone", ctx do
    assert {:ok, meeting} =
             Create.execute(
               params(ctx, "10:00", %{shared_availability_usernames: []}),
               @form
             )

    assert Guests.list_for_meeting(meeting.id) == []
  end
end
