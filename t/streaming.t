use Mojo::Base -strict, -signatures;

use Test::More;

use Mojolicious::Lite;
use Test::Mojo;
use MCP::Client;
use MCP::Constants qw(META_SUBSCRIPTION_ID METHOD_NOT_FOUND);
use MCP::Exception;
use MCP::Server;
use MCP::Server::Transport::HTTP;
use Mojo::IOLoop;
use Mojo::JSON qw(true);
use Mojo::Promise;
use Mojo::File qw(curfile);
use lib curfile->dirname->child('lib')->to_string;
use MCPHTTPTest qw(http_request);

my $server = MCP::Server->new;

$server->tool(
  name => 'echo',
  code => sub ($tool, $args) {
    return 'echo';
  }
);
$server->prompt(
  name => 'plan',
  code => sub ($prompt, $args) {
    return 'plan';
  }
);
$server->resource(
  uri  => 'file:///report',
  code => sub ($resource) {
    return 'report';
  }
);

$server->resource(
  uri    => 'file:///secret',
  scopes => ['mcp:secret'],
  code   => sub ($resource) {
    return 'secret';
  }
);
$server->resource_template(
  uri_template => 'user://{name}',
  code         => sub ($resource, $args) {
    return $args->{name};
  }
);

my $http = MCP::Server::Transport::HTTP->new(
  auth => sub ($c) {
    return {scopes => [split / /, $c->req->headers->header('X-Scopes') // '']};
  },
  heartbeat => 0,
  server    => $server,
  streaming => 1
);
any '/mcp'   => sub ($c) { $http->handle_request($c) };
any '/other' => $server->to_action;

my $t      = Test::Mojo->new;
my $client = MCP::Client->new(ua => $t->ua, url => $t->ua->server->url->path('/mcp'));

sub settle ($delay = 0.1) {
  my $tick = Mojo::Promise->new;
  Mojo::IOLoop->timer($delay => sub { $tick->resolve });
  return $tick->wait;
}

subtest 'Discovery' => sub {
  my $caps = $client->discover->{capabilities};
  is $caps->{prompts}{listChanged},   true, 'prompts listChanged advertised';
  is $caps->{resources}{listChanged}, true, 'resources listChanged advertised';
  is $caps->{resources}{subscribe},   true, 'resources subscribe advertised';
  is $caps->{tools}{listChanged},     true, 'tools listChanged advertised';

  my $other = MCP::Client->new(ua => $t->ua, url => $t->ua->server->url->path('/other'));
  is_deeply $other->discover->{capabilities}{tools}, {}, 'not advertised by another endpoint without streaming';
};

subtest 'Other methods' => sub {
  $t->get_ok('/mcp')->status_is(405)->json_is('/error' => 'Method not allowed');
  $t->delete_ok('/mcp')->status_is(405)->json_is('/error' => 'Method not allowed');
};

subtest 'List changed' => sub {
  my @messages;
  ok $client->listen(
    {promptsListChanged => true, resourceSubscriptions => true, toolsListChanged => true},
    sub ($message) {
      push @messages, $message;
      if (@messages == 1) {
        is $server->notify_list_changed('resources'), 0, 'nobody asked for resources';
        is $server->notify_list_changed('prompts'),   1, 'one client notified';
      }
      return @messages < 2;
    }
    ),
    'stream closed by callback';

  my $ack = $messages[0];
  is $ack->{jsonrpc}, '2.0',                                      'JSON-RPC version';
  is $ack->{method},  'notifications/subscriptions/acknowledged', 'acknowledged first';
  is_deeply $ack->{params}{notifications}, {promptsListChanged => true, toolsListChanged => true},
    'unsupported notification types dropped';
  ok my $id = $ack->{params}{_meta}{+META_SUBSCRIPTION_ID}, 'subscription id';

  my $changed = $messages[1];
  is $changed->{method}, 'notifications/prompts/list_changed', 'unsubscribed type never delivered';
  is $changed->{params}{_meta}{+META_SUBSCRIPTION_ID}, $id,    'subscription id';
  is scalar @messages,                                 2,      'no more messages';
};

subtest 'Resource updated' => sub {
  my $listen = sub ($uris) {
    my @messages;
    $client->listen(
      {resourceSubscriptions => $uris},
      sub ($message) {
        push @messages, $message;
        if (@messages == 1) {
          $server->notify_resource_updated($_) for qw(file:///other file:///secret user://sri file:///report);
          $server->notify_list_changed('resources');
        }
        return ($message->{params}{uri} // '') ne 'file:///report';
      }
    );
    return @messages;
  };

  my $uris = ['file:///report', 'file:///secret', 'file:///missing', 'user://sri', undef, {}];
  my ($ack, @updates) = $listen->($uris);
  is_deeply $ack->{params}{notifications}, {resourceSubscriptions => ['file:///report', 'user://sri']},
    'only readable resources';
  is_deeply [map { $_->{params}{uri} } @updates], ['user://sri', 'file:///report'], 'right updates';
  is $updates[0]{method},                               'notifications/resources/updated', 'notification method';
  is $updates[0]{params}{_meta}{+META_SUBSCRIPTION_ID}, $ack->{params}{_meta}{+META_SUBSCRIPTION_ID}, 'subscription id';

  $client->transport->headers({'X-Scopes' => 'mcp:secret'});
  ($ack, @updates) = $listen->($uris);
  is_deeply [map { $_->{params}{uri} } @updates], ['file:///secret', 'user://sri', 'file:///report'],
    'scope has been granted';
  $client->transport->headers({});
};

subtest 'List changed (no subscriptions)' => sub {
  settle;
  is_deeply $server->subscriptions, [], 'subscription removed on disconnect';
  is $server->notify_list_changed('tools'), 0, 'nobody notified';
};

subtest 'Heartbeat' => sub {
  $http->heartbeat(0.1);

  my ($headers, $request) = http_request('subscriptions/listen', {notifications => {toolsListChanged => true}});
  my $tx = $t->ua->build_tx(POST => $t->ua->server->url->path('/mcp') => $headers => json => $request);
  $t->ua->start_p($tx)->catch(sub { });
  Mojo::IOLoop->one_tick until $tx->res->code || $tx->error;
  is $tx->res->code,                  200,                 'stream open';
  is $tx->res->headers->content_type, 'text/event-stream', 'right content type';

  # SSE parser strips comments
  my $bytes = '';
  Mojo::IOLoop->stream($tx->connection)->on(read => sub ($stream, $chunk) { $bytes .= $chunk });
  settle 0.5;
  like $bytes, qr/: keepalive/, 'heartbeat sent';

  Mojo::IOLoop->remove($tx->connection);
  $http->heartbeat(0);
  settle;
  is_deeply $server->subscriptions, [], 'subscription removed on disconnect';
};

subtest 'Failed subscription' => sub {
  my $other = MCP::Client->new(ua => $t->ua, url => $t->ua->server->url->path('/other'));
  my $code  = METHOD_NOT_FOUND;
  eval {
    $other->listen({toolsListChanged => true}, sub ($message) {1});
  };
  like $@, qr/^Error $code: Method 'subscriptions\/listen' not found/, 'right error';
};

subtest 'Notifications of a tool that is not asynchronous' => sub {
  my $server = MCP::Server->new;
  $server->tool(
    name => 'count',
    code => sub ($tool, $args) {
      $tool->context->notify_progress($_) for 1 .. 3;
      MCP::Exception->throw_error(-1, 'Rejected', status => 400) if $args->{fail};
      return 'done';
    }
  );
  $t->app->routes->any('/count' => $server->to_action);
  my $client = MCP::Client->new(ua => $t->ua, url => '/count');

  my @progress;
  my $options = {progress => sub ($progress, @) { push @progress, $progress }};
  is $client->call_tool('count', {}, $options)->{content}[0]{text}, 'done', 'right result';
  is_deeply \@progress, [1, 2, 3], 'right order';

  my $code;
  $t->ua->once(
    start => sub ($ua, $tx) {
      $tx->on(finish => sub ($tx) { $code = $tx->res->code });
    }
  );
  eval { $client->call_tool('count', {fail => 1}, $options) };
  is $@->message, 'Rejected', 'right error';
  is $code,       400,        'status is more important than the notifications';
};

done_testing;
