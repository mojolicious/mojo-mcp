use Mojo::Base -strict, -signatures;
use utf8;

use Test::More;

use MCP::Server::RequestState;

subtest 'Seal and unseal' => sub {
  my $state  = MCP::Server::RequestState->new(secret => 'secret');
  my $sealed = $state->seal({name => '♥'}, 'alice');
  is_deeply $state->unseal($sealed, 'alice'), {name => '♥'}, 'right data';
  is $state->unseal($state->seal(0)), 0, 'false value without a binding';

  is $state->unseal("X$sealed",   'alice'), undef, 'changed payload';
  is $state->unseal("${sealed}X", 'alice'), undef, 'changed signature';
  is $state->unseal("$sealed\n",  'alice'), undef, 'additional newline';
  is $state->unseal('nonsense',   'alice'), undef, 'wrong format';
  is $state->unseal($sealed,      'bob'),   undef, 'wrong binding';
  is $state->unseal($sealed), undef, 'no binding';
  is(MCP::Server::RequestState->new(secret => 'other')->unseal($sealed, 'alice'), undef, 'wrong secret');
};

subtest 'Expired' => sub {
  my $state = MCP::Server::RequestState->new(secret => 'secret', timeout => -1);
  is $state->unseal($state->seal({step => 2})), undef, 'no data';
};

subtest 'No secret' => sub {
  for my $secret (undef, '') {
    my $state = MCP::Server::RequestState->new(secret => $secret);
    eval { $state->seal({}) };
    like $@, qr/^No secret for request state at \Q@{[__FILE__]}\E/, 'right error';
    ok !eval { $state->unseal('a.b'); 1 }, 'nothing is accepted without a secret';
  }
};

done_testing;
