// storm: the outside of the storm, one thread and epoll per process.
//   storm load <spec>    arrivals at a fixed rate (open loop) or N clients (closed)
//   storm hold <spec>    opens connections, leaves them idle, says what became of them
//   storm slow <spec>    clients that read or send a few bytes at a time
//   storm proxy <listen> <host> <port>   TCP proxy; "delay <ms>" on stdin
// A spec is a file of lines, see `key` below and driver.py, which writes it.
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/epoll.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>
#ifndef IP_BIND_ADDRESS_NO_PORT
#define IP_BIND_ADDRESS_NO_PORT 24
#endif

static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec / 1e9; }
static void die(const char *m) { fprintf(stderr, "storm: %s: %s\n", m, strerror(errno)); exit(2); }

// ---- the spec ------------------------------------------------------------
// One kind of request: "req <name> <weight> <head file> <body file or ->
// <keyed 0|1>". "@K@" (20 characters with its padding) in head or body becomes
// the number of the write. A head may come in several versions (sessions,
// tokens), one after another in the file, each closed by its empty line.
typedef struct { char name[32]; double weight; char **heads; int *hl; int nh; char *body; int bl, keyed; } req;
static req reqs[32]; static int nreq;
static int port = 8000, conns = 64, sources = 4, count = 0, want_ws = 0, alive = 0; static double rate, duration = 10, timeout_s = 10;
static long long key0; static char ledger[512], mode[32] = "";
static char *slurp(const char *p, int *n) {
  FILE *f = fopen(p, "r"); if (!f) die(p);
  char *b = 0; int l = 0, r; do { b = realloc(b, l + 65537); r = fread(b + l, 1, 65536, f); l += r; } while (r > 0);
  fclose(f); b[l] = 0; *n = l; return b;
}
static void spec(const char *p) {
  FILE *f = fopen(p, "r"); if (!f) die(p);
  char line[4096], a[512], b[512];
  while (fgets(line, sizeof line, f)) {
    if (sscanf(line, "port %d", &port) == 1 || sscanf(line, "conns %d", &conns) == 1 || sscanf(line, "rate %lf", &rate) == 1 ||
        sscanf(line, "duration %lf", &duration) == 1 || sscanf(line, "timeout %lf", &timeout_s) == 1 || sscanf(line, "key0 %lld", &key0) == 1 ||
        sscanf(line, "sources %d", &sources) == 1 || sscanf(line, "ledger %511s", ledger) == 1 || sscanf(line, "count %d", &count) == 1 ||
        sscanf(line, "ws %d", &want_ws) == 1 || sscanf(line, "alive %d", &alive) == 1 || sscanf(line, "mode %31s", mode) == 1) continue;
    req *q = &reqs[nreq];
    if (sscanf(line, "req %31s %lf %511s %511s %d", q->name, &q->weight, a, b, &q->keyed) == 5) {
      int n; char *h = slurp(a, &n);
      for (char *s = h, *e; (e = strstr(s, "\r\n\r\n")); s = e + 4) {
        q->heads = realloc(q->heads, ++q->nh * sizeof *q->heads); q->hl = realloc(q->hl, q->nh * sizeof *q->hl);
        q->hl[q->nh - 1] = e + 4 - s; q->heads[q->nh - 1] = strndup(s, e + 4 - s);
      }
      if (strcmp(b, "-")) q->body = slurp(b, &q->bl);
      nreq++;
    } else if (line[0] != '\n') { fprintf(stderr, "storm: spec: %s", line); exit(2); }
  }
  fclose(f);
}

// ---- connections -----------------------------------------------------------
enum { IDLE, CONNECTING, BUSY, WS_WAIT, WS_OPEN, DEAD };
typedef struct conn {
  int fd, state, used, kind, hn, in_body, close_after, wl, wo, slot; char head[2048]; char *wbuf;
  long left; int chunk; char cl[32]; int cn;                 // body: what is left; chunk: 0 none, 1 size line, 2 data, 3 its CRLF, 4 trailer
  int status, retry_after; long got; double due, start; long long key; struct conn *next;
} conn;
static int ep; static long opened;
static int dial(int p, int rcvbuf) {
  int fd = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK, 0), one = 1; if (fd < 0) return -1;
  setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
  if (rcvbuf) setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvbuf, sizeof rcvbuf);
  setsockopt(fd, IPPROTO_IP, IP_BIND_ADDRESS_NO_PORT, &one, sizeof one);
  // Every source address has a range of local ports of its own.
  struct sockaddr_in s = {.sin_family = AF_INET}, a = {.sin_family = AF_INET, .sin_port = htons(p)};
  s.sin_addr.s_addr = htonl(0x7f000002 + opened++ % sources); a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  if (bind(fd, (void *)&s, sizeof s)) { close(fd); return -1; }
  if (connect(fd, (void *)&a, sizeof a) && errno != EINPROGRESS) { close(fd); return -1; }
  return fd;
}
static void watch(conn *c, int op, unsigned ev) { struct epoll_event e = {.events = ev, .data.ptr = c}; if (epoll_ctl(ep, op, c->fd, &e)) die("epoll_ctl"); }

// Feeds bytes of a response. 1: complete, 0: more to come, -1: not HTTP.
static int feed(conn *c, const char *p, long n) {
  c->got += n;
  while (n > 0) {
    if (!c->in_body) {
      if (c->hn >= (int)sizeof c->head - 1) {
        // A long head: what decides is in it already, only its end is awaited.
        memmove(c->head + 1024, c->head + c->hn - 3, 3); c->hn = 1027;
      }
      c->head[c->hn++] = *p++; n--; c->head[c->hn] = 0;
      // Read each header line as it ends, so a long head needs no large buffer.
      if (c->hn < 2 || c->head[c->hn - 1] != '\n') continue;
      char *l = c->head;
      if (c->hn == 2) {
        if (c->status == 100) { c->status = 0; c->hn = 0; continue; }
        if (c->status == 101) return 1;
        if (c->status == 204 || c->status == 304 || (!c->chunk && c->left == 0)) return 1;
        if (c->left < 0 && !c->chunk) return -1;
        c->in_body = 1; c->cn = 0; c->hn = 0; continue;
      }
      if (!c->status) { if (strncmp(l, "HTTP/1.", 7)) return -1; c->status = atoi(l + 9); c->left = -1; c->chunk = 0; }
      else if (!strncasecmp(l, "content-length:", 15)) c->left = atol(l + 15);
      else if (!strncasecmp(l, "transfer-encoding:", 18)) c->chunk = 1;
      else if (!strncasecmp(l, "retry-after:", 12)) c->retry_after = atoi(l + 12) > 0;
      else if (!strncasecmp(l, "connection:", 11) && strcasestr(l, "close")) c->close_after = 1;
      c->hn = 0; continue;
    }
    if (!c->chunk || c->chunk == 2) {
      long t = n < c->left ? n : c->left; p += t; n -= t; c->left -= t;
      if (c->left) return 0;
      if (!c->chunk) return 1;
      c->chunk = 3; c->cn = 0; continue;
    }
    char ch = *p++; n--;
    if (c->cn < 30) c->cl[c->cn++] = ch;
    if (ch != '\n') continue;
    c->cl[c->cn] = 0;
    if (c->chunk == 1) { c->left = strtol(c->cl, 0, 16); c->chunk = c->left ? 2 : 4; }
    else if (c->chunk == 3) c->chunk = 1;
    else if (c->cn <= 2) return 1;
    c->cn = 0;
  }
  return 0;
}
static void fresh(conn *c) { c->hn = c->in_body = c->status = c->retry_after = c->close_after = c->chunk = 0; c->left = -1; c->got = 0; }

// ---- load --------------------------------------------------------------------
// What became of a request.
enum { OK, SHED, SHED_BARE, HTTP_4XX, HTTP_5XX, REFUSED, CUT_FRESH, CUT_REUSED, TIMEOUT, GARBLED, NOUT };
static const char *outs[] = {"ok", "shed", "shed_without_retry_after", "http_4xx", "http_5xx", "connect_failed", "cut_fresh", "cut_reused", "timeout", "garbled"};
typedef struct { float at, lat; uint8_t kind, out; uint16_t status; } rec;
static rec *recs; static long nrec, caprec; static double t0; static FILE *led; static conn *idle_list, **busy; static int nbusy, nopen, peak;
static uint64_t seed = 88172645463325252ull;
static double rnd(void) { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; return (seed >> 11) / 9007199254740992.0; }
static void note(int kind, int out, int status, double due, double end, long long key) {
  if (nrec == caprec) { caprec = caprec ? caprec * 2 : 1 << 20; recs = realloc(recs, caprec * sizeof *recs); if (!recs) die("memory"); }
  recs[nrec++] = (rec){due - t0, end - due, kind, out, status};
  // Success, refused (an answer that is none), or unknown (no answer).
  if (key && led) fprintf(led, "%lld %s %c %d\n", key, reqs[kind].name, out == OK ? 'A' : out == REFUSED || out <= HTTP_5XX ? 'R' : 'U', status);
}
static void unbusy(conn *c) { busy[c->slot] = busy[--nbusy]; busy[c->slot]->slot = c->slot; }
static void drop(conn *c) { close(c->fd); free(c->wbuf); c->wbuf = 0; c->state = DEAD; c->fd = -1; nopen--; }
static conn *graveyard;
static void bury(conn *c) { drop(c); c->next = graveyard; graveyard = c; }
static void push(conn *c) {
  while (c->wo < c->wl) {
    ssize_t w = send(c->fd, c->wbuf + c->wo, c->wl - c->wo, MSG_NOSIGNAL);
    if (w < 0) { if (errno == EAGAIN) watch(c, EPOLL_CTL_MOD, EPOLLIN | EPOLLOUT | EPOLLRDHUP); return; } // a reset shows in the read
    c->wo += w;
  }
  watch(c, EPOLL_CTL_MOD, EPOLLIN | EPOLLRDHUP);
}
static void subst(char *b, int n, long long key) {
  char k[21]; snprintf(k, sizeof k, "%lld", key); int l = strlen(k);
  for (char *p = b; (p = memmem(p, b + n - p, "@K@", 3)); p += l) memcpy(p, k, l);
}
static void issue(double due) {
  static long long seq; double w = rnd(); int k = 0; while (k < nreq - 1 && (w -= reqs[k].weight) >= 0) k++;
  req *q = &reqs[k]; long long key = q->keyed ? key0 + ++seq : 0; double t = now();
  conn *c = idle_list;
  if (c) idle_list = c->next;
  else {
    if (nopen >= conns) { note(k, REFUSED, 1, due, t, key); return; }
    int fd = dial(port, 0);
    if (fd < 0) { note(k, REFUSED, 0, due, t, key); return; }
    if ((c = graveyard)) graveyard = c->next; else if (!(c = malloc(sizeof *c))) die("memory");
    memset(c, 0, sizeof *c); c->fd = fd; nopen++; if (nopen > peak) peak = nopen;
  }
  fresh(c); int h = q->nh > 1 ? (int)(rnd() * q->nh) : 0;
  c->kind = k; c->key = key; c->due = due; c->start = t; c->wl = q->hl[h] + q->bl; c->wo = 0;
  c->wbuf = realloc(c->wbuf, c->wl); memcpy(c->wbuf, q->heads[h], q->hl[h]); if (q->bl) memcpy(c->wbuf + q->hl[h], q->body, q->bl);
  if (key) subst(c->wbuf, c->wl, key);
  c->slot = nbusy; busy[nbusy++] = c;
  if (c->used) { c->state = BUSY; push(c); }
  else { c->state = CONNECTING; watch(c, EPOLL_CTL_ADD, EPOLLIN | EPOLLOUT | EPOLLRDHUP); }
}
static void settle(conn *c, int out, int keep) {
  double t = now(); note(c->kind, out, c->status, c->due, t, c->key); unbusy(c);
  if (keep) { c->used = 1; c->state = IDLE; c->next = idle_list; idle_list = c; } else bury(c);
}
static void unlist(conn *c) { for (conn **p = &idle_list; *p; p = &(*p)->next) if (*p == c) { *p = c->next; return; } }
static void event(conn *c, unsigned ev) {
  static char buf[1 << 18];
  if (c->state == DEAD) return;
  if (c->state == IDLE) { unlist(c); bury(c); return; } // the server closed a connection nobody used
  if (c->state == CONNECTING) {
    int e = 0; socklen_t l = sizeof e; getsockopt(c->fd, SOL_SOCKET, SO_ERROR, &e, &l);
    if (e) { settle(c, REFUSED, 0); return; }
    if (!(ev & EPOLLOUT)) return;
    c->state = BUSY; push(c); if (!(ev & EPOLLIN)) return;
  } else if (ev & EPOLLOUT) push(c);
  if (!(ev & (EPOLLIN | EPOLLRDHUP | EPOLLHUP | EPOLLERR))) return;
  for (;;) {
    ssize_t r = recv(c->fd, buf, sizeof buf, 0);
    if (r < 0 && errno == EAGAIN) return;
    if (r <= 0) { settle(c, c->used ? CUT_REUSED : CUT_FRESH, 0); return; }
    int f = feed(c, buf, r);
    if (f < 0) { settle(c, GARBLED, 0); return; }
    if (f) {
      int s = c->status, o = s < 400 ? OK : s == 503 ? (c->retry_after ? SHED : SHED_BARE) : s < 500 ? HTTP_4XX : HTTP_5XX;
      settle(c, o, !c->close_after && c->wo == c->wl); return;
    }
  }
}
static int byf(const void *a, const void *b) { float x = *(float *)a, y = *(float *)b; return (x > y) - (x < y); }
static float *tmp;
static void pct(const char *n, long from, int want, int kind, double a, double b) {
  long k = 0; for (long i = from; i < nrec; i++) if ((recs[i].out == want || (want == SHED && recs[i].out == SHED_BARE)) && (kind < 0 || recs[i].kind == kind) && recs[i].at >= a && recs[i].at < b) tmp[k++] = recs[i].lat;
  qsort(tmp, k, sizeof *tmp, byf);
  if (k) printf("\"%s\":{\"n\":%ld,\"p50\":%.2f,\"p90\":%.2f,\"p99\":%.2f,\"max\":%.2f}", n, k, tmp[k / 2] * 1e3, tmp[(long)(k * .9)] * 1e3, tmp[(long)(k * .99)] * 1e3, tmp[k - 1] * 1e3);
  else printf("\"%s\":{\"n\":0,\"p50\":null,\"p90\":null,\"p99\":null,\"max\":null}", n);
}
static volatile sig_atomic_t stop; static void on_stop(int s) { (void)s; stop = 1; }
static int load(void) {
  if (ledger[0] && !(led = fopen(ledger, "w"))) die(ledger);
  busy = malloc((conns + 1) * sizeof *busy); ep = epoll_create1(0); seed ^= key0 * 2654435761u + port;
  struct epoll_event ev[512]; t0 = now(); double next = t0, end = t0 + duration, sweep = t0, late = 0; long sent = 0;
  signal(SIGTERM, on_stop); signal(SIGINT, on_stop);
  for (;;) {
    double t = now(); int open_ = t < end && !stop;
    if (open_ && rate > 0) for (int i = 0; next <= t && i < 256; i++) { if (t - next > late) late = t - next; issue(next); sent++; next = t0 + sent / rate; }
    if (open_ && rate == 0) while (nbusy < conns) { issue(now()); sent++; }
    if (!open_ && !nbusy) break;
    double w = rate > 0 && open_ ? next - now() : .05; int ms = w <= .001 ? 0 : w > .05 ? 50 : (int)(w * 1000);
    int n = epoll_wait(ep, ev, 512, ms);
    for (int i = 0; i < n; i++) event(ev[i].data.ptr, ev[i].events);
    if (t - sweep > .1) { sweep = t; for (int i = nbusy - 1; i >= 0; i--) if (t - busy[i]->start > timeout_s) settle(busy[i], busy[i]->state == CONNECTING ? REFUSED : TIMEOUT, 0); }
  }
  if (led) fclose(led);
  tmp = malloc((nrec + 1) * sizeof *tmp); double el = stop ? now() - t0 : duration;
  struct rusage u; getrusage(RUSAGE_SELF, &u);
  long tot[NOUT] = {0}, st[600] = {0}; for (long i = 0; i < nrec; i++) { tot[recs[i].out]++; if (recs[i].status < 600) st[recs[i].status]++; }
  printf("{\"seconds\":%.2f,\"sent\":%ld,\"sent_late_ms\":%.2f,\"generator_cpu\":%.2f,\"peak_connections\":%d,\"dialled\":%ld", el, sent, late * 1e3,
         (u.ru_utime.tv_sec + u.ru_stime.tv_sec + (u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6) / (now() - t0), peak, opened);
  for (int o = 0; o < NOUT; o++) printf(",\"%s\":%ld", outs[o], tot[o]);
  long full = 0; for (long i = 0; i < nrec; i++) full += recs[i].out == REFUSED && recs[i].status == 1;
  printf(",\"generator_full\":%ld", full); // of connect_failed: `conns` were open already
  printf(",\"status\":{"); for (int s = 2, f = 0; s < 600; s++) if (st[s]) printf("%s\"%d\":%ld", f++ ? "," : "", s, st[s]);
  printf("},"); pct("accepted", 0, OK, -1, 0, 1e9); printf(","); pct("refused", 0, SHED, -1, 0, 1e9);
  printf(",\"kinds\":{"); for (int k = 0; k < nreq; k++) { if (k) printf(","); pct(reqs[k].name, 0, OK, k, 0, 1e9); }
  printf("},\"kind_outcomes\":{");
  for (int k = 0; k < nreq; k++) { long t[NOUT] = {0}; for (long i = 0; i < nrec; i++) if (recs[i].kind == k) t[recs[i].out]++;
    printf("%s\"%s\":{", k ? "," : "", reqs[k].name); for (int o = 0, f = 0; o < NOUT; o++) if (t[o]) printf("%s\"%s\":%ld", f++ ? "," : "", outs[o], t[o]); printf("}"); }
  // One line per second (per ten for a long run), by when the request was due.
  int step = duration > 300 ? 10 : 1, ns = (int)(el / step) + 1; printf("},\"step\":%d,\"timeline\":[", step);
  for (int s = 0; s < ns; s++) { long t[NOUT] = {0}, k = 0; for (long i = 0; i < nrec; i++) if ((int)(recs[i].at / step) == s) { t[recs[i].out]++; if (recs[i].out == OK) tmp[k++] = recs[i].lat; }
    qsort(tmp, k, sizeof *tmp, byf); printf("%s[%ld,%ld,%ld,%.2f,%.2f]", s ? "," : "", t[OK], t[SHED] + t[SHED_BARE], nrec ? t[HTTP_4XX] + t[HTTP_5XX] + t[REFUSED] + t[CUT_FRESH] + t[CUT_REUSED] + t[TIMEOUT] + t[GARBLED] : 0, k ? tmp[k / 2] * 1e3 : 0, k ? tmp[(long)(k * .99)] * 1e3 : 0); }
  printf("]}\n"); return 0;
}

// ---- hold: idle connections and WebSockets ---------------------------------
static void raw(conn *c, const char *s) { if (send(c->fd, s, strlen(s), MSG_NOSIGNAL) < 0) c->close_after = 1; }
static int hold(void) {
  ep = epoll_create1(0); conn *all = calloc(count, sizeof *all); long up = 0, ready = 0, closed = 0, bad = 0, echoed = 0; int st = 0;
  struct epoll_event ev[512]; char buf[65536]; double begin = now(), t = begin, full = 0; int i = 0; signal(SIGTERM, on_stop); int asked = 0; double ask = 0;
  static const char wsreq[] = "GET /api/echo HTTP/1.1\r\nhost: storm.test\r\nupgrade: websocket\r\nconnection: Upgrade\r\nsec-websocket-version: 13\r\nsec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n";
  static const char ping[] = "GET /api/notes/1 HTTP/1.1\r\nhost: storm.test\r\n\r\n";
  static const char frame[] = "\x81\x82\0\0\0\0hi";
  for (;;) {
    t = now();
    // `rate` new connections a second (the storm is about holding them).
    while (i < count && i < (t - begin) * rate) {
      conn *c = &all[i]; c->fd = dial(port, 0); if (c->fd < 0) { bad++; c->state = DEAD; } else { c->state = CONNECTING; c->kind = i < want_ws ? 1 : i < want_ws + alive ? 2 : 0; watch(c, EPOLL_CTL_ADD, EPOLLIN | EPOLLOUT | EPOLLRDHUP); } i++; }
    if (i == count && !full && ready + bad + closed >= count) { full = t; printf("{\"held\":%ld,\"failed\":%ld,\"closed\":%ld,\"status\":%d,\"seconds\":%.1f}\n", ready, bad, closed, st, t - begin); fflush(stdout); }
    // On SIGTERM: does each WebSocket still echo, is each connection still there?
    if ((stop || (full && t - full > duration)) && !asked) { asked = 1; ask = t; for (int j = 0; j < i; j++) if (all[j].state == WS_OPEN) { if (send(all[j].fd, frame, 8, MSG_NOSIGNAL) < 0) all[j].close_after = 1; } }
    if (asked && (echoed + 0 >= want_ws || t - ask > 10)) break;
    int n = epoll_wait(ep, ev, 512, 5);
    for (int k = 0; k < n; k++) {
      conn *c = ev[k].data.ptr; if (c->state == DEAD) continue;
      if (c->state == CONNECTING && (ev[k].events & (EPOLLOUT | EPOLLERR))) {
        int e = 0; socklen_t l = sizeof e; getsockopt(c->fd, SOL_SOCKET, SO_ERROR, &e, &l);
        if (e) { bad++; close(c->fd); c->state = DEAD; continue; }
        up++; watch(c, EPOLL_CTL_MOD, EPOLLIN | EPOLLRDHUP); fresh(c);
        if (c->kind == 0) { c->state = IDLE; ready++; } else { c->state = WS_WAIT; raw(c, c->kind == 1 ? wsreq : ping); }
      }
      if (ev[k].events & (EPOLLIN | EPOLLRDHUP | EPOLLHUP)) {
        ssize_t r = recv(c->fd, buf, sizeof buf, 0);
        if (r < 0 && errno == EAGAIN) continue;
        if (r <= 0) { if (c->state == WS_WAIT) bad++; else { closed++; ready--; } close(c->fd); c->state = DEAD; continue; }
        if (c->state == WS_WAIT && feed(c, buf, r) == 1) { st = c->status; int ok = c->kind == 1 ? c->status == 101 : c->status == 200; if (ok) { ready++; c->hn = 0; c->state = c->kind == 1 ? WS_OPEN : IDLE; } else { bad++; close(c->fd); c->state = DEAD; } }
        else if (c->state == WS_OPEN && asked) {
          // The frame may come in pieces: its head, then its text.
          for (ssize_t j = 0; j < r && c->hn < 4; j++) c->head[c->hn++] = buf[j];
          if (c->hn == 4 && !c->used && !memcmp(c->head, "\x81\x02hi", 4)) { c->used = 1; echoed++; }
        }
      }
    }
  }
  printf("{\"held\":%ld,\"failed\":%ld,\"closed\":%ld,\"echoed\":%ld,\"echo_ms\":%.1f}\n", ready, bad, closed, echoed, (now() - ask) * 1e3); return 0;
}

// ---- slow readers and senders ------------------------------------------------
static int slow(void) { // `count` of each; both take a few bytes every 100 ms
  conn *all = calloc(2 * count, sizeof *all); int nb; char *body = slurp("/dev/null", &nb); (void)body; char b[512]; signal(SIGTERM, on_stop);
  long done = 0, cut = 0, got = 0, put = 0; double begin = now();
  static const char rd[] = "GET /api/large HTTP/1.1\r\nhost: storm.test\r\n\r\n";
  static const char wr[] = "POST /api/login HTTP/1.1\r\nhost: storm.test\r\ncontent-type: application/json\r\ncontent-length: 100000\r\n\r\n";
  for (int i = 0; i < 2 * count; i++) { all[i].fd = dial(port, i < count ? 4096 : 0); if (all[i].fd < 0) cut++; usleep(2000); if (all[i].fd >= 0) raw(&all[i], i < count ? rd : ""); }
  while (!stop && now() - begin < duration) {
    for (int i = 0; i < 2 * count; i++) { conn *c = &all[i]; if (c->fd < 0) continue; ssize_t r;
      if (i < count) { r = recv(c->fd, b, 256, 0); if (r > 0) got += r; }
      else {
        // The head goes out byte after byte too, a few a turn.
        if (c->wo < (int)sizeof wr - 1) { int l = sizeof wr - 1 - c->wo; if (l > 8) l = 8; r = send(c->fd, wr + c->wo, l, MSG_NOSIGNAL); } else r = send(c->fd, " ", 1, MSG_NOSIGNAL);
        if (r > 0) { c->wo += r; put += r; }
        char x[256]; ssize_t q = recv(c->fd, x, sizeof x, 0); if (q > 0) { done++; close(c->fd); c->fd = -1; continue; } if (q == 0) r = 0;
      }
      if (r == 0 || (r < 0 && errno != EAGAIN)) { cut++; close(c->fd); c->fd = -1; } }
    usleep(100000);
  }
  long open_ = 0; for (int i = 0; i < 2 * count; i++) open_ += all[i].fd >= 0;
  printf("{\"open\":%ld,\"cut\":%ld,\"answered\":%ld,\"read\":%ld,\"written\":%ld}\n", open_, cut, done, got, put); return 0;
}

// ---- proxy: a database that answers late -------------------------------------
typedef struct piece { struct piece *next; double at; int n, o; char b[]; } piece;
typedef struct side { int fd; struct side *peer; piece *head, **tail; int late, eof; } side;
static int proxy(int lp, const char *host, int p) {
  int one = 1, l = socket(AF_INET, SOCK_STREAM, 0); struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons(lp)}; a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  setsockopt(l, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one); if (bind(l, (void *)&a, sizeof a) || listen(l, 1024)) die("proxy");
  inet_pton(AF_INET, host, &a.sin_addr); a.sin_port = htons(p); ep = epoll_create1(0); double delay = 0; static side *sides[65536]; static char buf[1 << 16];
  struct epoll_event e = {.events = EPOLLIN, .data.fd = l}, ev[256]; epoll_ctl(ep, EPOLL_CTL_ADD, l, &e); e.data.fd = 0; fcntl(0, F_SETFL, O_NONBLOCK); epoll_ctl(ep, EPOLL_CTL_ADD, 0, &e);
  puts("ready"); fflush(stdout);
  for (;;) {
    int n = epoll_wait(ep, ev, 256, 2); if (n < 0 && errno != EINTR) die("epoll");
    for (int i = 0; i < n; i++) { int fd = ev[i].data.fd;
      if (fd == 0) { int r = read(0, buf, 200); if (r == 0) return 0; if (r > 0) { buf[r] = 0; sscanf(buf, "delay %lf", &delay); printf("delay %.0f\n", delay); fflush(stdout); } continue; }
      if (fd == l) { int c = accept(l, 0, 0), s = socket(AF_INET, SOCK_STREAM, 0); if (c < 0) continue; if (connect(s, (void *)&a, sizeof a)) { close(c); close(s); continue; }
        side *x = calloc(1, sizeof *x), *y = calloc(1, sizeof *y); *x = (side){c, y, 0, 0, 0, 0}; *y = (side){s, x, 0, 0, 1, 0}; x->tail = &x->head; y->tail = &y->head; sides[c] = x; sides[s] = y;
        for (int k = 0; k < 2; k++) { int f = k ? s : c; setsockopt(f, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one); fcntl(f, F_SETFL, O_NONBLOCK); e.data.fd = f; e.events = EPOLLIN; epoll_ctl(ep, EPOLL_CTL_ADD, f, &e); } continue; }
      side *s = sides[fd]; if (!s) continue; int r = recv(fd, buf, sizeof buf, 0); if (r < 0 && errno == EAGAIN) continue;
      if (r <= 0) { side *q = s->peer; close(s->fd); close(q->fd); sides[s->fd] = sides[q->fd] = 0; continue; }
      piece *c = malloc(sizeof *c + r); c->next = 0; c->n = r; c->o = 0; memcpy(c->b, buf, r); c->at = now() + (s->peer->late ? delay / 1e3 : 0); *s->peer->tail = c; s->peer->tail = &c->next; }
    double t = now();
    for (int f = 3; f < 4096; f++) for (side *s = sides[f]; s && s->head && s->head->at <= t;) { piece *c = s->head; int w = send(f, c->b + c->o, c->n - c->o, MSG_NOSIGNAL); if (w < 0) break; c->o += w; if (c->o < c->n) break; s->head = c->next; if (!s->head) s->tail = &s->head; free(c); }
  }
}

int main(int n, char **v) {
  struct rlimit r; getrlimit(RLIMIT_NOFILE, &r); r.rlim_cur = r.rlim_max; setrlimit(RLIMIT_NOFILE, &r); signal(SIGPIPE, SIG_IGN);
  if (n == 5 && !strcmp(v[1], "proxy")) return proxy(atoi(v[2]), v[3], atoi(v[4]));
  if (n != 3) { fprintf(stderr, "usage: storm load|hold|slow <spec> | proxy <listen> <host> <port>\n"); return 64; }
  spec(v[2]);
  return !strcmp(v[1], "load") ? load() : !strcmp(v[1], "hold") ? hold() : slow();
}
