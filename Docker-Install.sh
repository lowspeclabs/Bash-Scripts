#!/bin/bash

# Docker Installation Script for Debian
# This script installs Docker Engine on Debian-based systems

set -e

# Color codes for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# Check if running as root
if [[ $EUID -ne 0 ]]; then
   echo -e "${RED}Error: This script must be run as root${NC}" 
   exit 1
fi

echo -e "${GREEN}Starting Docker installation on Debian...${NC}\n"

# Update package index
echo -e "${YELLOW}Updating package index...${NC}"
apt-get update

# Install prerequisites
echo -e "${YELLOW}Installing prerequisites...${NC}"
apt-get install -y \
    ca-certificates \
    curl \
    gnupg \
    lsb-release

# Create directory for apt keyrings
echo -e "${YELLOW}Setting up Docker repository...${NC}"
install -m 0755 -d /etc/apt/keyrings

# Add Docker's official GPG key
curl -fsSL https://download.docker.com/linux/debian/gpg | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
chmod a+r /etc/apt/keyrings/docker.gpg

# Set up the Docker repository
echo \
  "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/debian \
  $(lsb_release -cs) stable" | tee /etc/apt/sources.list.d/docker.list > /dev/null

# Update package index again
echo -e "${YELLOW}Updating package index with Docker repository...${NC}"
apt-get update

# Install Docker Engine, CLI, and plugins
echo -e "${YELLOW}Installing Docker Engine...${NC}"
apt-get install -y \
    docker-ce \
    docker-ce-cli \
    containerd.io \
    docker-buildx-plugin \
    docker-compose-plugin

# Start and enable Docker service
echo -e "${YELLOW}Starting Docker service...${NC}"
systemctl start docker
systemctl enable docker

# Verify installation
echo -e "${YELLOW}Verifying Docker installation...${NC}"
docker --version

# Run hello-world container to verify
echo -e "${YELLOW}Testing Docker with hello-world container...${NC}"
docker run hello-world

echo -e "\n${GREEN}Docker installation completed successfully!${NC}\n"

# Prompt to create a Docker user
read -p "Would you like to create a new user for Docker? (y/n): " create_user

if [[ $create_user =~ ^[Yy]$ ]]; then
    # Get username
    read -p "Enter username for the new Docker user: " username
    
    # Check if user already exists
    if id "$username" &>/dev/null; then
        echo -e "${YELLOW}User $username already exists. Adding to docker group...${NC}"
        usermod -aG docker "$username"
    else
        # Create user with home directory
        echo -e "${YELLOW}Creating user $username...${NC}"
        useradd -m -s /bin/bash "$username"
        
        # Prompt for shell selection
        echo -e "\nAvailable shells:"
        echo "1) /bin/bash (default)"
        echo "2) /bin/zsh"
        echo "3) /bin/sh"
        echo "4) Custom path"
        read -p "Select shell (1-4) [1]: " shell_choice
        
        case $shell_choice in
            2)
                if command -v zsh &>/dev/null; then
                    usermod -s /bin/zsh "$username"
                    echo -e "${GREEN}Shell set to /bin/zsh${NC}"
                else
                    echo -e "${RED}zsh not found. Installing...${NC}"
                    apt-get install -y zsh
                    usermod -s /bin/zsh "$username"
                fi
                ;;
            3)
                usermod -s /bin/sh "$username"
                echo -e "${GREEN}Shell set to /bin/sh${NC}"
                ;;
            4)
                read -p "Enter custom shell path: " custom_shell
                if [ -f "$custom_shell" ]; then
                    usermod -s "$custom_shell" "$username"
                    echo -e "${GREEN}Shell set to $custom_shell${NC}"
                else
                    echo -e "${RED}Shell not found. Keeping default /bin/bash${NC}"
                fi
                ;;
            *)
                echo -e "${GREEN}Using default shell /bin/bash${NC}"
                ;;
        esac
        
        # Set password
        echo -e "\n${YELLOW}Set password for user $username:${NC}"
        passwd "$username"
        
        # Add user to docker group
        echo -e "${YELLOW}Adding $username to docker group...${NC}"
        usermod -aG docker "$username"
        
        echo -e "${GREEN}User $username created and added to docker group!${NC}"
    fi
else
    echo -e "${YELLOW}Skipping user creation.${NC}"
    echo -e "${YELLOW}Note: To use Docker as a non-root user, add your user to the docker group:${NC}"
    echo -e "  sudo usermod -aG docker \$USER"
fi

# Prompt for reboot
echo -e "\n${YELLOW}A reboot is recommended to ensure all changes take effect.${NC}"
read -p "Would you like to reboot now? (y/n): " reboot_choice

if [[ $reboot_choice =~ ^[Yy]$ ]]; then
    echo -e "${GREEN}Rebooting system...${NC}"
    reboot
else
    echo -e "${YELLOW}Please remember to reboot your system later.${NC}"
    echo -e "${GREEN}Installation complete!${NC}"
fi
