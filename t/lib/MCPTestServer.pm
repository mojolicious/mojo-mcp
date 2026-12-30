package MCPTestServer;
use Mojo::Base 'Exporter', -signatures;

use MCP::Server;
use Mojo::Promise;

our @EXPORT_OK = qw(test_server);

# The same server for all client transports
sub test_server () {
  my $server = MCP::Server->new(name => 'TestServer');
  $server->log->level('fatal');
  $server->prompt(name => 'fail', code => sub ($prompt, $args) { die 'Secret' });
  $server->resource(uri => 'file:///test', code => sub ($resource) {'I ♥ MCP'});

  my $cancelled = 0;
  my %tools     = (
    cancelled => sub ($tool, $args) {$cancelled},
    changed   => sub ($tool, $args) {
      $server->notify_list_changed('tools');
      return $server->notify_list_changed('tools');
    },
    delete => sub ($tool, $args) {
      my $context = $tool->context;
      my $confirm = $context->input_response('confirm') // {};
      return "$confirm->{action} $context->{request_state}{step}" if $confirm->{action} && $context->request_state;
      my $params = {message => 'Really?', requestedSchema => {type => 'object', properties => {}}};
      return $tool->input_required({confirm => {method => 'elicitation/create', params => $params}}, {step => 1});
    },
    echo => sub ($tool, $args) { delete $args->{msg} },
    fail => sub ($tool, $args) { die 'Secret' },
    pid  => sub ($tool, $args) {$$},
    quit => sub ($tool, $args) { exit 0 },
    slow => sub ($tool, $args) {
      my $context = $tool->context;
      $context->on(cancelled => sub (@) { $cancelled++ });
      $context->notify_progress($_, 2, "Step $_") for 1, 2;
      return Mojo::Promise->timer($args->{delay} => "slow $args->{delay}");
    }
  );
  $server->tool(name => $_, code => $tools{$_}) for sort keys %tools;

  return $server;
}

1;
