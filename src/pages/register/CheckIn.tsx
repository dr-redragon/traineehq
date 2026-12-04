import { useSearchParams } from "react-router-dom";
import { useEffect, useState } from "react";
import { useQuery } from "@tanstack/react-query";
import { CheckCircle2, Loader2 } from "lucide-react";
import { Button } from "@/components/ui/button";
import { Card, CardContent } from "@/components/ui/card";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from "@/components/ui/select";
import { Skeleton } from "@/components/ui/skeleton";
import { RegisterPageShell } from "@/components/register/RegisterPageShell";
import { checkIn, fetchPublicRoster, fetchPublicSession } from "@/lib/register/liveApi";
import { gradesOf } from "@/lib/register/constants";
import { readOptions } from "@/lib/register/options";
import { Checkbox } from "@/components/ui/checkbox";
import { RETENTION_DAYS, privacyLine } from "@/lib/register/checkInCopy";
import { rememberCheckIn } from "@/lib/register/checkInMemory";

const NOT_LISTED = "__not_listed__";

/**
 * The page a QR code opens. Deliberately anonymous — a trainee has no account,
 * and the session id in the link is the whole of their authority.
 *
 * It asks for as little as it can: a name from the register's own list, an
 * address only when one is not already on file, and the grade they hold today,
 * which changes between rotations and so is captured per sign-in rather than
 * held on the person.
 */
export default function CheckIn() {
  const [params] = useSearchParams();
  const sessionId = params.get("s") ?? "";

  const [traineeId, setTraineeId] = useState("");
  const [typedName, setTypedName] = useState("");
  const [email, setEmail] = useState("");
  const [grade, setGrade] = useState("");
  const [ticked, setTicked] = useState<string[]>([]);
  const [submitting, setSubmitting] = useState(false);
  const [done, setDone] = useState<{ name: string; enrolled: boolean } | null>(null);
  const [problem, setProblem] = useState("");

  const session = useQuery({
    queryKey: ["public-session", sessionId],
    queryFn: () => fetchPublicSession(sessionId),
    enabled: !!sessionId,
    retry: false,
  });

  const roster = useQuery({
    queryKey: ["public-roster", sessionId],
    queryFn: () => fetchPublicRoster(sessionId),
    enabled: !!sessionId && !!session.data,
    retry: false,
  });

  const chosen = roster.data?.trainees.find((t) => t.id === traineeId);
  const notListed = traineeId === NOT_LISTED;
  const name = notListed ? typedName.trim() : chosen?.name ?? "";

  // What this register asks for at sign-in (Settings › Sign-in).
  const options = readOptions(session.data?.options);
  const isEvent = session.data?.kind === "event";
  // Consent is only ever asked of somebody giving an address, at an event.
  const boxes = isEvent ? options.consents : [];

  // Somebody the register already holds an address for does not have to type it
  // again; anybody else does, if the register asks for addresses at all.
  const emailNeeded = notListed || (!!chosen && !chosen.has_email);
  const showEmail = options.askEmail !== "off";
  const emailRequired = options.askEmail === "required" && emailNeeded;

  useEffect(() => { setProblem(""); }, [traineeId, typedName, email, grade]);

  if (!sessionId) {
    return <Shell><Message title="This sign-in link is incomplete">
      Scan the QR code again, or ask the organiser for a fresh link.
    </Message></Shell>;
  }

  if (session.isLoading) {
    return <Shell><Skeleton className="h-40 w-full" /></Shell>;
  }

  if (session.isError || !session.data) {
    return <Shell><Message title="This sign-in link is not valid any more">
      The teaching day may have been unpublished. Ask the organiser for a fresh link.
    </Message></Shell>;
  }

  if (!options.qrCheckIn) {
    return <Shell><Message title="Sign-in is done by the organiser">
      This day does not use QR sign-in. Let the organiser know you are here and they will mark
      you present.
    </Message></Shell>;
  }

  if (done) {
    return (
      <Shell>
        <Card>
          <CardContent className="space-y-4 py-10 text-center">
            <CheckCircle2 className="mx-auto h-12 w-12 text-success" />
            <div className="space-y-1.5">
              <h1 className="font-display text-xl font-bold">You're signed in</h1>
              <p className="text-sm text-muted-foreground">
                {done.name} · {session.data.title}
              </p>
            </div>
            {done.enrolled && (
              <p className="mx-auto max-w-sm text-xs text-muted-foreground">
                {isEvent
                  ? "You weren't on the delegate list, so you've been added to it."
                  : "You weren't on the register's list, so you've been added to it — you'll be there for future teaching days too."}
              </p>
            )}
            {options.feedback && (
              <p className="mx-auto max-w-sm text-xs text-muted-foreground">
                After the session you'll be asked for a short piece of feedback
                {options.certificates === "after-feedback" ? ", and your certificate is emailed to you as soon as you give it." : "."}
              </p>
            )}
          </CardContent>
        </Card>
      </Shell>
    );
  }

  const submit = async () => {
    if (!name) { setProblem("Choose your name, or add it if it isn't listed."); return; }
    if (emailRequired && !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email.trim())) {
      setProblem("A valid email address is needed so your certificate can be sent.");
      return;
    }

    setSubmitting(true);
    try {
      const result = await checkIn({
        sessionId, name, email: showEmail ? email.trim() : "", grade: options.askGrade ? grade || undefined : undefined,
        localTraineeId: notListed ? null : traineeId || null,
        consents: showEmail ? ticked : [],
      });
      // Remembered so the feedback form can identify them without ever showing
      // anybody a list of who attended.
      rememberCheckIn(sessionId, { attendeeId: result.attendee.id, name });
      setDone({ name, enrolled: result.enrolled });
    } catch (e) {
      setProblem(e instanceof Error ? e.message : "Something went wrong — please try again.");
    } finally {
      setSubmitting(false);
    }
  };

  return (
    <Shell>
      <div className="space-y-1">
        <h1 className="font-display text-xl font-bold tracking-tight">
          {session.data.title}
        </h1>
        <p className="text-sm text-muted-foreground">
          {new Date(session.data.session_date).toLocaleDateString("en-GB", {
            day: "numeric", month: "long", year: "numeric",
          })}
          {session.data.location ? ` · ${session.data.location}` : ""}
        </p>
      </div>

      <Card>
        <CardContent className="space-y-4 p-4">
          <div className="space-y-1.5">
            <Label htmlFor="who" className="text-xs">Your name</Label>
            <Select value={traineeId} onValueChange={setTraineeId}>
              <SelectTrigger id="who">
                <SelectValue placeholder={roster.isLoading ? "Loading…" : "Choose your name"} />
              </SelectTrigger>
              <SelectContent>
                {(roster.data?.trainees ?? []).map((t) => (
                  <SelectItem key={t.id} value={t.id}>{t.name}</SelectItem>
                ))}
                {options.selfEnrol && <SelectItem value={NOT_LISTED}>My name is not on the list</SelectItem>}
              </SelectContent>
            </Select>
            {!options.selfEnrol && (
              <p className="text-[11px] text-muted-foreground">Not on the list? Please see one of the organisers.</p>
            )}
          </div>

          {notListed && (
            <div className="space-y-1.5">
              <Label htmlFor="typed" className="text-xs">Your full name</Label>
              <Input id="typed" value={typedName} autoFocus
                onChange={(e) => setTypedName(e.target.value)} placeholder="First and last name" />
            </div>
          )}

          {options.askGrade && <div className="space-y-1.5">
            <Label htmlFor="grade" className="text-xs">
              Grade <span className="text-muted-foreground">(as of today)</span>
            </Label>
            <Select value={grade} onValueChange={setGrade}>
              <SelectTrigger id="grade"><SelectValue placeholder="Choose" /></SelectTrigger>
              <SelectContent>
                {gradesOf(roster.data).map((g) => <SelectItem key={g} value={g}>{g}</SelectItem>)}
              </SelectContent>
            </Select>
          </div>}

          {showEmail && <div className="space-y-1.5">
            <Label htmlFor="email" className="text-xs">
              Email {emailRequired
                ? <span className="text-destructive">*</span>
                : <span className="text-muted-foreground">{emailNeeded ? "(optional)" : "(we already have one on file)"}</span>}
            </Label>
            <Input id="email" type="email" inputMode="email" value={email}
              onChange={(e) => setEmail(e.target.value)}
              placeholder={emailNeeded ? "you@nhs.net" : "Leave blank to keep the one on file"} />
            {isEvent ? (
              <p className="text-[11px] leading-[16px] text-muted-foreground">
                {privacyLine(boxes.length > 0)} Never shown to other delegates
                {boxes.length ? `; if you tick nothing it's deleted ${RETENTION_DAYS} days after the event.` : `, and deleted ${RETENTION_DAYS} days after the event.`}
              </p>
            ) : (
              <p className="text-[11px] text-muted-foreground">
                {options.certificates === "off"
                  ? "Used only to contact you about this day. Never shown to other attendees."
                  : "Used only to send your certificate. Never shown to other attendees."}
              </p>
            )}
          </div>}

          {showEmail && boxes.length > 0 && (
            <fieldset className="space-y-2.5">
              <legend className="sr-only">Keeping in touch</legend>
              {boxes.map((b) => (
                <label key={b.id} className="flex cursor-pointer items-start gap-2.5 text-sm leading-[20px]">
                  <Checkbox className="mt-0.5" checked={ticked.includes(b.id)}
                    onCheckedChange={(v) => setTicked((cur) => (v ? [...cur, b.id] : cur.filter((x) => x !== b.id)))} />
                  <span>{b.label}</span>
                </label>
              ))}
            </fieldset>
          )}

          {problem && <p className="text-sm text-destructive">{problem}</p>}

          <Button className="w-full" onClick={submit} disabled={submitting}>
            {submitting
              ? <><Loader2 className="mr-1.5 h-4 w-4 animate-spin" /> Signing in…</>
              : "Sign in"}
          </Button>
        </CardContent>
      </Card>
    </Shell>
  );
}

function Shell({ children }: { children: React.ReactNode }) {
  return <RegisterPageShell>{children}</RegisterPageShell>;
}

function Message({ title, children }: { title: string; children: React.ReactNode }) {
  return (
    <Card>
      <CardContent className="space-y-2 py-10 text-center">
        <h1 className="font-display text-lg font-bold">{title}</h1>
        <p className="mx-auto max-w-sm text-sm text-muted-foreground">{children}</p>
      </CardContent>
    </Card>
  );
}
