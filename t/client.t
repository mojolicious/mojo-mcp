use Mojo::Base -strict, -signatures;

use Test::More;

use Mojolicious::Lite;
use Test::Mojo;
use MCP::Client;
use MCP::Constants qw(PROTOCOL_VERSION);
use MCP::Server;
use Mojo::IOLoop::Server;

my $server = MCP::Server->new;
$server->tool(name => 'version', code => sub ($tool, $args) { $tool->context->protocol_version });

any '/mcp'  => $server->to_action;
any '/auth' => $server->to_action({auth => sub ($c) {undef}});
any '/html' => {text => 'Bad gateway', status => 502};
any '/none' => {text => ''};

app->log->level('fatal');

my $t = Test::Mojo->new;

sub client ($path, %args) {
  return MCP::Client->new(ua => $t->ua, url => $t->ua->server->url->path($path), %args);
}

subtest 'Version negotiation' => sub {
  my $client = client('/mcp', protocol_version => '2025-11-25');
  is $client->call_tool('version')->{content}[0]{text}, PROTOCOL_VERSION, 'version of the server';
  is $client->protocol_version,                         PROTOCOL_VERSION, 'version has been remembered';
};

subtest 'Notification' => sub {
  my $notification = client('/mcp')->build_notification('notifications/foo');
  is client('/mcp')->send_request($notification), undef, 'no response';
  is_deeply $notification->{params}, {}, 'notification has not been changed';
};

subtest 'Unexpected responses' => sub {
  for my $method (qw(discover list_tools)) {
    eval { client('/auth')->$method };
    like $@, qr/^401 response: Unauthorized/, "unauthorized $method";
  }
  eval { client('/html')->discover };
  like $@, qr/^502 response: Bad Gateway/, 'not JSON';
  eval { client('/none')->discover };
  like $@, qr/^No response/, 'empty response';
};

subtest 'Failed subscriptions' => sub {
  my $listen = sub ($client) {
    eval {
      $client->listen({}, sub ($message) {1});
    } ? undef : $@;
  };
  like $listen->(client('/auth')), qr/^401 response: Unauthorized/, 'unauthorized';
  like $listen->(client('/mcp')),  qr/^Error -32601: /,             'not supported';
};

subtest 'Connection refused' => sub {
  my @warnings;
  local $SIG{__WARN__} = sub { push @warnings, shift };
  my $port = Mojo::IOLoop::Server->generate_port;
  eval { MCP::Client->new(url => "http://127.0.0.1:$port/mcp")->discover };
  like $@, qr/^Connection error: /, 'right error';
  is_deeply \@warnings, [], 'no warnings';
};

done_testing;
