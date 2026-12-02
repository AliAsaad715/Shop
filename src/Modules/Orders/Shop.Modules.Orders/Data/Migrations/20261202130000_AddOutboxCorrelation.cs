using Microsoft.EntityFrameworkCore.Migrations;

#nullable disable

namespace Shop.Modules.Orders.Data.Migrations;

public partial class AddOutboxCorrelation : Migration
{
    protected override void Up(MigrationBuilder migrationBuilder)
    {
        migrationBuilder.AddColumn<string>(name: "correlation_id", schema: "orders", table: "outbox_messages",
            type: "character varying(32)", maxLength: 32, nullable: true);
        migrationBuilder.AddColumn<string>(name: "correlation_origin", schema: "orders", table: "outbox_messages",
            type: "character varying(20)", maxLength: 20, nullable: true);
    }

    protected override void Down(MigrationBuilder migrationBuilder)
    {
        migrationBuilder.DropColumn(name: "correlation_id", schema: "orders", table: "outbox_messages");
        migrationBuilder.DropColumn(name: "correlation_origin", schema: "orders", table: "outbox_messages");
    }
}
