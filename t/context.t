use Mojo::Base -strict, -signatures;

use Test::More;

use MCP::Constants qw(INVALID_PARAMS);
use MCP::Server::Context;

subtest 'Request state' => sub {
  my %defaults = (principal => 'alice', state_binding => 'tools/call', state_secret => 'secret');
  my $state    = MCP::Server::Context->new(%defaults)->seal_state({step => 2});
  my $unseal   = sub ($state, %args) {
    my $result = eval { MCP::Server::Context->new(%defaults, %args, raw_request_state => $state)->request_state };
    return $result unless my $err = $@;
    isa_ok $err, 'MCP::Exception', 'right exception';
    is $err->code, INVALID_PARAMS, 'right code';
    return $err->message;
  };

  my $invalid = 'Invalid or expired request state';
  is_deeply $unseal->($state), {step => 2}, 'right state';
  is $unseal->(undef),                                  undef,    'no state';
  is $unseal->("X$state"),                              $invalid, 'changed payload';
  is $unseal->("${state}X"),                            $invalid, 'changed signature';
  is $unseal->('nonsense'),                             $invalid, 'wrong format';
  is $unseal->($state, principal => 'bob'),             $invalid, 'wrong principal';
  is $unseal->($state, principal => undef),             $invalid, 'no principal';
  is $unseal->($state, state_binding => 'prompts/get'), $invalid, 'wrong binding';
  is $unseal->($state, state_secret => 'other'),        $invalid, 'wrong secret';

  my $expired = MCP::Server::Context->new(%defaults, state_timeout => -1)->seal_state({step => 2});
  is $unseal->($expired), $invalid, 'expired';
};

subtest 'Input responses' => sub {
  is(MCP::Server::Context->new->input_response('a'), undef, 'no responses');

  my $context
    = MCP::Server::Context->new(input_responses => {a => {action => 'accept'}, b => 'accept', c => ['accept']});
  is_deeply $context->input_response('a'), {action => 'accept'}, 'right response';
  is $context->input_response('b'), undef, 'string';
  is $context->input_response('c'), undef, 'array';
  is $context->input_response('d'), undef, 'missing';
};

subtest 'Malformed input responses' => sub {
  my $responses = {a => {action => 'accept', content => 'x'}, b => {action => 'decline'}, c => {content => [{}]}};
  my $context   = MCP::Server::Context->new(input_responses => $responses);
  is $context->input_response('a'), undef, 'content is not an object';
  is_deeply $context->input_response('b'), {action  => 'decline'}, 'no content';
  is_deeply $context->input_response('c'), {content => [{}]},      'sampling content can be a list';
};

subtest 'Log levels' => sub {
  my @levels = qw(debug info notice warning error critical alert emergency);
  for my $i (0 .. $#levels) {
    my $context = MCP::Server::Context->new(log_level => $levels[$i]);
    is_deeply [grep { $context->notify_log($_ => 'x') } @levels], [@levels[$i .. $#levels]], "minimum $levels[$i]";
  }
  is(MCP::Server::Context->new->notify_log(emergency => 'x'), undef, 'not requested');
};

subtest 'Scopes' => sub {
  is(MCP::Server::Context->new->has_scope('a'), 1, 'no restrictions');
  is(MCP::Server::Context->new(scopes => [])->has_scope,              1, 'nothing needed');
  is(MCP::Server::Context->new(scopes => [])->has_scope('a'),         0, 'not granted');
  is(MCP::Server::Context->new(scopes => ['a'])->has_scope('a'),      1, 'granted');
  is(MCP::Server::Context->new(scopes => ['a'])->has_scope('a', 'b'), 0, 'only one granted');
};

subtest 'Buffer' => sub {
  my $context = MCP::Server::Context->new;
  $context->notify('foo');
  is $context->flush, 0, 'no stream';

  my @sent;
  $context->stream(sub ($message) {
    push @sent, $message->{method};
  });
  is $context->flush, 1, 'one notification';
  $context->notify('bar');
  is_deeply \@sent, ['foo', 'bar'], 'right order';
};

subtest 'Cancellation' => sub {
  my $context = MCP::Server::Context->new;
  my $events  = 0;
  $context->on(cancelled => sub ($context) { $events++ });
  is $context->is_cancelled, 0, 'not cancelled';
  $context->cancel->cancel;
  is $context->is_cancelled,  1,     'cancelled';
  is $events,                 1,     'one event';
  is $context->notify('foo'), undef, 'no more notifications';
};

subtest 'Missing capabilities' => sub {
  my $missing = sub ($declared, $method, $params = {}) {
    return MCP::Server::Context->new(client_capabilities => $declared)
      ->missing_capabilities({foo => {method => $method, params => $params}});
  };

  is_deeply $missing->({}, 'elicitation/create'), {elicitation => {form => {}}}, 'form is the default';
  is_deeply $missing->({elicitation => {}}, 'elicitation/create'), {}, 'form is supported';
  is_deeply $missing->({elicitation => {}}, 'elicitation/create', {mode => 'url'}), {elicitation => {url => {}}},
    'only form is supported';
  is_deeply $missing->({elicitation => {url => {}}}, 'elicitation/create'), {elicitation => {form => {}}},
    'only URL is supported';
  is_deeply $missing->({elicitation => 'x'}, 'elicitation/create'), {elicitation => {form => {}}}, 'invalid capability';
  is_deeply $missing->({}, 'roots/list'),                           {roots => {}},                 'no roots';
  is_deeply $missing->({roots => {}}, 'roots/list'),                {},               'roots are supported';
  is_deeply $missing->({}, 'sampling/createMessage'),               {sampling => {}}, 'no sampling';
  is_deeply $missing->({sampling => {}}, 'sampling/createMessage'), {},               'sampling is supported';

  for my $param (qw(tools toolChoice)) {
    is_deeply $missing->({sampling => {}}, 'sampling/createMessage', {$param => {}}), {sampling => {tools => {}}},
      "no support for $param";
  }
  is_deeply $missing->(undef, 'roots/list'), {roots => {}}, 'nothing declared';
};

done_testing;
