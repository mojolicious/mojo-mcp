use Mojo::Base -strict, -signatures;

use Test::More;

use Mojolicious::Lite;
use Test::Mojo;
use MCP::Server;
use MCP::Server::Transport::HTTP;
use Mojo::IOLoop;
use Mojo::JSON qw(from_json);
use Mojo::Promise;
use Mojo::File qw(curfile);
use lib curfile->dirname->child('lib')->to_string;
use MCPHTTPTest qw(http_request);

my $server = MCP::Server->new;

my $observed = {};
$server->tool(
  name => 'slow',
  code => sub ($tool, $args) {
    my $context = $tool->context;
    my $promise = Mojo::Promise->new;
    my $id      = Mojo::IOLoop->recurring(0.05 => sub { $context->notify_progress(1, 2, 'working') });

    $observed = {cancelled => 0, before => $context->is_cancelled};
    $context->on(
      cancelled => sub ($context) {
        Mojo::IOLoop->remove($id);
        $observed->{cancelled}++;
        $observed->{after}  = $context->is_cancelled;
        $observed->{notify} = $context->notify('notifications/message', {data => 'too late'});
        $promise->resolve('finished');
      }
    );

    $context->notify_progress(0, 2, 'starting');
    return $promise;
  }
);

my $silent;
$server->tool(
  name => 'silent',
  code => sub ($tool, $args) {
    $silent = {promise => Mojo::Promise->new, cancelled => 0};
    $tool->context->on(cancelled => sub ($context) { $silent->{cancelled}++ });
    return $silent->{promise};
  }
);

my $http = MCP::Server::Transport::HTTP->new(server => $server);
any '/mcp' => sub ($c) { $http->handle_request($c) };

my $t = Test::Mojo->new;

subtest 'Cancellation by closing the response stream' => sub {
  my ($headers, $body) = http_request('tools/call', {name => 'slow', _meta => {progressToken => 'p1'}});

  my @messages;
  my $tx = $t->ua->build_tx(POST => $t->ua->server->url->path('/mcp') => $headers => json => $body);
  $tx->res->content->on(
    sse => sub ($content, $event = undef) {
      return unless $event && $event->{text};
      push @messages, from_json($event->{text});
      Mojo::IOLoop->remove($tx->connection);
    }
  );
  $t->ua->start_p($tx)->catch(sub { });
  Mojo::IOLoop->one_tick until $tx->is_finished || $tx->error;

  is $tx->res->code,                                 200,                      'stream open';
  is $tx->res->headers->content_type,                'text/event-stream',      'right content type';
  is $tx->res->headers->header('X-Accel-Buffering'), 'no',                     'buffering disabled';
  is scalar @messages,                               1,                        'first message';
  is $messages[0]{method},                           'notifications/progress', 'buffered notification flushed';
  is $messages[0]{params}{message},                  'starting',               'progress message';

  my $tick = Mojo::Promise->new;
  Mojo::IOLoop->timer(0.2 => sub { $tick->resolve });
  $tick->wait;

  is $observed->{before},    0,     'not cancelled while running';
  is $observed->{cancelled}, 1,     'cancelled event emitted';
  is $observed->{after},     1,     'cancelled afterwards';
  is $observed->{notify},    undef, 'notifications declined after cancellation';
};

sub silent_call () {
  my ($headers, $body) = http_request('tools/call', {name => 'silent'});
  $silent = undef;
  my $tx = $t->ua->build_tx(POST => $t->ua->server->url->path('/mcp') => $headers => json => $body);
  $t->ua->start_p($tx)->catch(sub { });
  Mojo::IOLoop->one_tick until $silent;
  return $tx;
}

subtest 'Cancellation before the response stream is open' => sub {
  my $tx = silent_call();
  is $tx->res->code, undef, 'no response yet';
  Mojo::IOLoop->remove($tx->connection);
  Mojo::IOLoop->one_tick until $silent->{cancelled};
  is $silent->{cancelled}, 1, 'cancelled event emitted';
};

subtest 'Heartbeat' => sub {
  $http->heartbeat(0.1);

  my $tx = silent_call();
  Mojo::IOLoop->one_tick until $tx->res->code;
  is $tx->res->code,                                 200,                 'stream open';
  is $tx->res->headers->content_type,                'text/event-stream', 'right content type';
  is $tx->res->headers->header('X-Accel-Buffering'), 'no',                'buffering disabled';

  my $bytes = '';
  Mojo::IOLoop->stream($tx->connection)->on(read => sub ($stream, $chunk) { $bytes .= $chunk });
  Mojo::IOLoop->one_tick until $bytes =~ /: keepalive/;
  $silent->{promise}->resolve('done');
  Mojo::IOLoop->one_tick until $tx->is_finished;
  like $bytes, qr/"text":"done"/, 'result received';
  is $silent->{cancelled}, 0, 'not cancelled';

  $http->heartbeat(30);
};

done_testing;
