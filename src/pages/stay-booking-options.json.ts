// The two pick-lists a Stays booking can link to: overnight public events and member names. Both are already public
// (the Events and Members pages show them), but they exist only as build-time data (an Astro content collection and
// src/data/members.ts), which a Netlify Function or the admin Worker cannot read at runtime. The live admin page embeds
// them in its HTML (src/pages/internal/accommodation-calendar.astro); this file gives the same lists to tvc-admin-next,
// whose Worker reads it. Nothing private belongs here: no contact detail, no unit, no booking.
//
// It carries every non-draft English overnight event with its dates, not only upcoming ones, so the reader filters by
// today's date and the list stays right between builds. The filters otherwise match the live page: English only (kn/ta
// siblings are skipped) and more than one day (a day event has no stay to book).
import type { APIRoute } from 'astro';
import { getCollection } from 'astro:content';
import { durationDays } from '../utils/events';
import { members } from '../data/members';

export const GET: APIRoute = async () => {
  const events = (await getCollection('events', (e) => !e.data.draft && !e.id.startsWith('kn/') && !e.id.startsWith('ta/')))
    .filter((e) => durationDays(e.data.date, e.data.endDate) > 1)
    .sort((a, b) => a.data.date.valueOf() - b.data.date.valueOf())
    .map((e) => ({
      slug: e.id,
      title: e.data.title,
      date: e.data.date.toISOString().slice(0, 10),
      endDate: (e.data.endDate ?? e.data.date).toISOString().slice(0, 10),
      // nights, not days: a 2-day event (date + 1 endDate) is a 1-night stay.
      nights: durationDays(e.data.date, e.data.endDate) - 1,
    }));
  return new Response(JSON.stringify({ events, members: members.map((m) => m.name) }), {
    headers: { 'content-type': 'application/json; charset=utf-8' },
  });
};
